# Realizes a NixOS host's memory budgets: one systemd slice per workload class, sized from the
# host's entry of fleet.json. The batch is a parent slice, and the classes it lists are its
# children. Modules that run a class's work put it into `${fleetModel.slices.<class>.unit}.slice`.
{ config, lib, ... }:
let
  host = config.fleetModel.self;
  batch = host.batch or null;
  # Classes and the batch, each with its resolved Slice.
  resolved = host.slices // lib.optionalAttrs (batch != null) { inherit batch; };
  inBatch = class: batch != null && builtins.elem class batch.classes;
  limits =
    class: s:
    {
      MemoryMax = toString s.memory;
    }
    // lib.optionalAttrs (slices.${class}.high != null) { MemoryHigh = toString slices.${class}.high; }
    // lib.optionalAttrs (s ? swap) { MemorySwapMax = toString s.swap; }
    // lib.optionalAttrs (s ? cpuWeight) { CPUWeight = s.cpuWeight; }
    // lib.optionalAttrs (s ? ioWeight) { IOWeight = s.ioWeight; };
  slices = config.fleetModel.slices;
  units = lib.mapAttrsToList (_: s: s.unit) slices;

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
    lib.findFirst (slice: slice != "") "system.slice" (
      lib.reverseList (lib.toList (s.serviceConfig.Slice or [ ]))
    );
  stalled = lib.filterAttrs (
    _: s:
    s.enable && keepsRunning s && lib.any (t: below t (lib.removeSuffix ".slice" (sliceOf s))) throttled
  ) config.systemd.services;
in
{
  options.fleetModel.slices = lib.mkOption {
    description = "The slice of each workload class this host budgets, and of its batch.";
    default = { };
    type = lib.types.attrsOf (
      lib.types.submodule (
        { name, config, ... }:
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
            each = lib.mkOption {
              type = lib.types.nullOr lib.types.ints.positive;
              readOnly = true;
              default = resolved.${name}.each or null;
              description = "Bytes of the class's memory one job or session is planned at.";
            };
            slots = lib.mkOption {
              type = lib.types.nullOr lib.types.ints.unsigned;
              readOnly = true;
              default = if config.each == null then null else resolved.${name}.memory / config.each;
              description = "How many jobs or sessions of `each` the class holds at once.";
            };
            high = lib.mkOption {
              type = lib.types.nullOr lib.types.ints.positive;
              default = resolved.${name}.high or null;
              description = "Bytes of the slice's MemoryHigh, by default the class's. Null where the slice also holds a unit that keeps running: the class's jobs' own slice then takes the class's MemoryHigh.";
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
      message = "${name} keeps running in ${sliceOf s}, below a MemoryHigh that stalls it whenever that slice goes over. Run it outside the class, or give the MemoryHigh only to a slice of the class's jobs (fleetModel.slices.<class>.high = null).";
    }) stalled;

    # A slice holds work that outlives a switch. When a later system drops or renames it, the switch
    # would stop it with everything still running in it.
    systemd.slices = lib.mapAttrs' (
      class: s:
      lib.nameValuePair s.unit {
        unitConfig.X-StopOnRemoval = false;
        sliceConfig = limits class resolved.${class};
      }
    ) slices;
  };
}
