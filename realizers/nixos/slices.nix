# Realizes a NixOS host's workload classes: one systemd slice per class, sized from the host's entry of
# fleet.json. A class's slice protects its floor (MemoryLow) and has no ceiling unless it declares one:
# above its floor the class takes what is free, and the work that starts its units admits them by the
# host's free memory. A class with a ceiling, such as VMs that lock their guest's memory, gets it as
# MemoryMax (./vms.nix admits its units against it), and a class's `swap` becomes its MemorySwapMax. The batch
# is a parent slice, and the classes it lists are its children; its floor is theirs together, since the
# kernel protects a cgroup only within its ancestors' memory.low. systemd nests a slice by the dashes in
# its name, so fleet-batch.slice sits in fleet.slice, which gets the floors below it too. The services'
# slice keeps the sum of their own limits.
#
# A CPU or IO weight ranks a cgroup only among its siblings, so a slice that holds classes' slices gets
# the highest weight among them. No class then has less than its own weight against the work outside, and
# one that runs alone has at most its highest sibling's: classes that should yield to the agents all need
# a lower weight than theirs.
#
# When the host runs out of memory anyway, the kernel kills by OOM score: CI first, then builds and
# maintenance, then agents, and the system's services last. That order is best effort: the kernel adds
# a process's `oomScoreAdjust` to its share of the host's memory, 1000 for all of it, so a process that
# holds much, at a lower class's score, can still die before a small one at a higher score. MemoryMin
# and MemoryLow only keep memory from reclaim; the OOM killer may still pick any process whose score is
# above -1000, so nothing here makes a service outlive every class. Modules that run a class's work put
# it into `${fleetModel.slices.<class>.unit}.slice` with the class's `oomScoreAdjust`; the realizer
# refuses a service in a class's slice with another score.
{ config, lib, ... }:
let
  host = config.fleetModel.self;
  batch = host.batch or null;
  # Classes, the services' slice and the batch, each as fleet.json resolves it.
  resolved = host.slices // lib.optionalAttrs (batch != null) { inherit batch; };
  inBatch = class: batch != null && builtins.elem class batch.classes;
  # A class runs units that end by themselves or that someone waits for; the higher its score, the sooner
  # the kernel kills them. A user manager gives its units its own score plus 100 unless told otherwise.
  oomScores = {
    ci = 1000;
    builds = 500;
    maintenance = 500;
    agents = 300;
    # A VM is a thread's to start again, and its locked memory makes it the largest process anyway.
    vms = 500;
    # The simulators and emulators a device pool leases: an agent drives one as part of its session.
    devices = 300;
  };
  defaultWeight = 100;
  # What a slice that holds these gets: the highest weight among them.
  highest = attr: lib.foldl' (most: s: lib.max most (s.${attr} or defaultWeight)) 1;
  weights = held: {
    CPUWeight = highest "cpuWeight" held;
    IOWeight = highest "ioWeight" held;
  };
  settings =
    name: s:
    (
      if name == "services" then
        {
          MemoryMax = toString s.memory;
        }
        // lib.optionalAttrs (s ? high) { MemoryHigh = toString s.high; }
      else
        {
          MemoryLow = toString s.floor;
        }
        // lib.optionalAttrs (s ? ceiling) { MemoryMax = toString s.ceiling; }
    )
    // lib.optionalAttrs (s ? swap) { MemorySwapMax = toString s.swap; }
    // lib.optionalAttrs (s ? cpuWeight) { CPUWeight = s.cpuWeight; }
    // lib.optionalAttrs (s ? ioWeight) { IOWeight = s.ioWeight; };
  slices = config.fleetModel.slices;
  units = lib.mapAttrsToList (_: s: s.unit) slices;
  # The classes' own slices, with their floors.
  classUnits = lib.mapAttrsToList (name: s: {
    inherit (s) unit;
    floor = resolved.${name}.floor;
  }) (lib.filterAttrs (name: _: name != "services" && name != "batch") slices);
  # The slices that hold a class's slice by the dashes in its name and that no class or the batch is,
  # such as fleet.slice: each protects the floors of the classes below it.
  ancestors = lib.subtractLists units (
    lib.unique (
      lib.concatMap (
        c:
        let
          parts = lib.splitString "-" c.unit;
        in
        map (n: lib.concatStringsSep "-" (lib.take n parts)) (lib.range 1 (lib.length parts - 1))
      ) classUnits
    )
  );
  # The classes and the services below an ancestor, the batch's classes among them.
  heldBelow =
    ancestor:
    lib.attrValues (
      lib.filterAttrs (
        name: _: name != "batch" && lib.hasPrefix "${ancestor}-" slices.${name}.unit
      ) resolved
    );
  floorBelow =
    ancestor:
    lib.foldl' (
      sum: c: sum + (if lib.hasPrefix "${ancestor}-" c.unit then c.floor else 0)
    ) 0 classUnits;

  # A MemoryHigh stalls everything below its slice once the slice goes over. A job ends anyway, but a
  # unit that keeps running, such as an agent that holds a connection and the host's deploys, stops
  # answering. So below a class's slice, a slice with a MemoryHigh holds only jobs.
  below = slice: unit: unit == slice || lib.hasPrefix "${slice}-" unit;
  throttled = lib.attrNames (
    lib.filterAttrs (
      name: s:
      lib.any (unit: below unit name) units
      && !lib.elem (toString (s.sliceConfig.MemoryHigh or "infinity")) [
        "infinity"
        "max"
      ]
    ) config.systemd.slices
  );
  keepsRunning =
    s:
    (s.serviceConfig.Restart or "no") == "always"
    || (
      (s.serviceConfig.Type or "simple") != "oneshot"
      && s.wantedBy ++ s.requiredBy ++ (s.upheldBy or [ ]) != [ ]
    );
  # systemd takes the last of several settings and ignores blank ones.
  sliceOf =
    s:
    lib.removeSuffix ".slice" (
      lib.findFirst (slice: slice != "") "system.slice" (
        lib.reverseList (lib.toList (s.serviceConfig.Slice or [ ]))
      )
    );
  enabled = lib.filterAttrs (_: s: s.enable) config.systemd.services;
  stalled = lib.filterAttrs (
    _: s: keepsRunning s && lib.any (t: below t (sliceOf s)) throttled
  ) enabled;
  # The class whose slice holds a service, the deepest one where a class sits below another; null for
  # the services', the batch's and other slices. Agents' work runs as user units and SSH sessions, which
  # their manager and sshd score (realizers/nixos.nix at the repository root), so no service is checked
  # there.
  classOf =
    s:
    let
      holding = lib.filterAttrs (
        name: c: name != "services" && name != "batch" && name != "agents" && below c.unit (sliceOf s)
      ) slices;
    in
    if holding == { } then
      null
    else
      lib.last (lib.sortOn (name: lib.stringLength slices.${name}.unit) (lib.attrNames holding));
  misscored = lib.filterAttrs (
    _: s:
    let
      class = classOf s;
    in
    class != null && (s.serviceConfig.OOMScoreAdjust or 0) != slices.${class}.oomScoreAdjust
  ) enabled;
in
{
  options.fleetModel.slices = lib.mkOption {
    description = "The slice of each workload class this host budgets, of its services and of its batch.";
    default = { };
    type = lib.types.attrsOf (
      lib.types.submodule (
        { name, ... }:
        {
          options = {
            unit = lib.mkOption {
              type = lib.types.str;
              # systemd nests a slice by the dashes in its name, so a batch member's slice sits below the batch's.
              default =
                if name == "batch" then
                  "fleet-batch"
                else if inBatch name then
                  "fleet-batch-${name}"
                else
                  "fleet-${name}";
              description = "The slice's unit name without `.slice`. A class outside the batch may take an existing slice instead, such as `user` for everything logged-in users run.";
            };
            floor = lib.mkOption {
              type = lib.types.nullOr lib.types.ints.unsigned;
              readOnly = true;
              default = resolved.${name}.floor or null;
              description = "Bytes the slice protects (MemoryLow); null for the services' slice.";
            };
            ceiling = lib.mkOption {
              type = lib.types.nullOr lib.types.ints.positive;
              readOnly = true;
              default = resolved.${name}.ceiling or null;
              description = "Bytes the class's units hold together at most (MemoryMax); null where the class has no ceiling.";
            };
            reach = lib.mkOption {
              type = lib.types.nullOr lib.types.ints.unsigned;
              readOnly = true;
              default = resolved.${name}.reach or null;
              description = "Bytes the class can reach while every other class holds only its floor, for consumers that need a most it may hold, such as a CI agent's memory.";
            };
            each = lib.mkOption {
              type = lib.types.nullOr lib.types.ints.positive;
              readOnly = true;
              default = resolved.${name}.each or null;
              description = "Bytes one of the class's units is planned at, such as a CI job without a measured peak.";
            };
            slots = lib.mkOption {
              type = lib.types.nullOr lib.types.ints.unsigned;
              readOnly = true;
              default = resolved.${name}.slots or null;
              description = "How many of the class's units run at once at most.";
            };
            oomScoreAdjust = lib.mkOption {
              type = lib.types.ints.between (-1000) 1000;
              default = oomScores.${name} or 0;
              description = "The OOMScoreAdjust of the class's units, so the kernel kills CI first, then builds, maintenance and VMs, then agents and devices, when the host runs out of memory.";
            };
          };
        }
      )
    );
  };

  config = {
    fleetModel.slices = lib.mapAttrs (_: _: { }) resolved;

    assertions = [
      {
        assertion = lib.allUnique units;
        message = "Two workload classes share a slice: ${toString units}.";
      }
    ]
    ++ map (class: {
      assertion = slices.${class}.unit == "${slices.batch.unit}-${class}";
      message = "${class} is in the batch, so its slice must stay ${slices.batch.unit}-${class}.slice, below the batch's.";
    }) (lib.filter inBatch (lib.attrNames host.slices))
    ++ lib.mapAttrsToList (name: s: {
      assertion = false;
      message = "${name} keeps running in ${sliceOf s}.slice, below a MemoryHigh that stalls it whenever that slice goes over. Run it outside the class, or give the MemoryHigh only to a slice of the class's jobs.";
    }) stalled
    ++ lib.mapAttrsToList (name: s: {
      assertion = false;
      message = "${name} runs in ${sliceOf s}.slice, ${classOf s}'s, at OOMScoreAdjust ${
        toString (s.serviceConfig.OOMScoreAdjust or 0)
      }: give it the class's ${
        toString slices.${classOf s}.oomScoreAdjust
      } (fleetModel.slices.${classOf s}.oomScoreAdjust), so the kernel kills the classes in their order.";
    }) misscored;

    # A slice holds work that outlives a switch. When a later system drops or renames it, the switch
    # would stop it with everything still running in it.
    systemd.slices =
      lib.mapAttrs' (
        name: s:
        lib.nameValuePair s.unit {
          unitConfig.X-StopOnRemoval = false;
          sliceConfig =
            settings name resolved.${name}
            // lib.optionalAttrs (name == "batch") (weights (map (class: resolved.${class}) batch.classes));
        }
      ) slices
      // lib.genAttrs ancestors (ancestor: {
        unitConfig.X-StopOnRemoval = false;
        sliceConfig = {
          MemoryLow = toString (floorBelow ancestor);
        }
        // weights (heldBelow ancestor);
      });
  };
}
