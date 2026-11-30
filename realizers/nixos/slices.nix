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
    s:
    {
      MemoryMax = toString s.memory;
    }
    // lib.optionalAttrs (s ? high) { MemoryHigh = toString s.high; }
    // lib.optionalAttrs (s ? swap) { MemorySwapMax = toString s.swap; }
    // lib.optionalAttrs (s ? cpuWeight) { CPUWeight = s.cpuWeight; }
    // lib.optionalAttrs (s ? ioWeight) { IOWeight = s.ioWeight; };
  slices = config.fleetModel.slices;
  units = lib.mapAttrsToList (_: s: s.unit) slices;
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
    }) (lib.filter inBatch (lib.attrNames host.slices));

    # A slice holds work that outlives a switch. When a later system drops or renames it, the switch
    # would stop it with everything still running in it.
    systemd.slices = lib.mapAttrs' (
      class: s:
      lib.nameValuePair s.unit {
        unitConfig.X-StopOnRemoval = false;
        sliceConfig = limits resolved.${class};
      }
    ) slices;
  };
}
