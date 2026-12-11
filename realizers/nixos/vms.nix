# Places a host's VMs in its vms class (`budgets.vms`, a slice with a ceiling and no floor). Each VM
# unit runs in the class's slice below its own MemoryMax, at the class's OOM score, and starts only
# while the host has room for it. A VM that locks its guest's memory can't give it back once it runs,
# so its start is where the host says no: the unit's ExecCondition, `<unit>-admission`, skips the start
# and logs why. The unit stays inactive rather than failed, and whatever waits for it, such as a
# socket's proxy, can run the same command for the reason.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  vms = config.fleetModel.vms;
  slice = config.fleetModel.slices.vms or null;
  classed = slice != null && slice.ceiling != null;
  bytes =
    size:
    lib.toInt (lib.substring 0 (lib.stringLength size - 1) size)
    * {
      K = 1024;
      M = 1024 * 1024;
      G = 1024 * 1024 * 1024;
      T = 1024 * 1024 * 1024 * 1024;
    }
    .${lib.substring (lib.stringLength size - 1) 1 size};
  admission = pkgs.writeShellApplication {
    name = "fleet-vm-admission";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.gawk
      config.systemd.package
    ];
    runtimeEnv = {
      HOST = config.fleetModel.host;
      SLICE = "${slice.unit}.slice";
      CEILING = toString slice.ceiling;
    };
    text = builtins.readFile ./vm-admission.sh;
  };
in
{
  options.fleetModel.vms = lib.mkOption {
    description = "The host's VMs, by the name of the service unit that runs one.";
    default = { };
    type = lib.types.attrsOf (
      lib.types.submodule (
        { name, config, ... }:
        {
          options = {
            memory = lib.mkOption {
              type = lib.types.strMatching "[1-9][0-9]*[KMGT]";
              example = "8192M";
              description = "What the VM holds at most, its guest's memory and the emulator's overhead: the unit's MemoryMax, and the free memory its start needs.";
            };
            admission = lib.mkOption {
              type = lib.types.package;
              readOnly = true;
              default = pkgs.writeShellScriptBin "${name}-admission" ''
                exec ${lib.getExe admission} ${config.memory}
              '';
              description = "`<unit>-admission`: exits 0 when the host has room for the VM, and 1 with the reason otherwise. Run outside the unit while the VM runs, it counts the VM too.";
            };
          };
        }
      )
    );
  };

  config = lib.mkIf (vms != { }) (
    lib.mkMerge [
      {
        assertions = [
          {
            assertion = classed;
            message = "${toString (lib.attrNames vms)} run as VMs, but the host's vms class has no ceiling: give it `budgets.vms` with one.";
          }
        ]
        ++ lib.optionals classed (
          lib.mapAttrsToList (name: vm: {
            assertion = bytes vm.memory <= slice.ceiling;
            message = "${name} needs ${vm.memory}, more than the VMs' ceiling of ${toString slice.ceiling} bytes, so it could never start.";
          }) vms
        );
      }
      (lib.mkIf classed {
        environment.systemPackages = [ admission ] ++ lib.mapAttrsToList (_: vm: vm.admission) vms;
        systemd.services = lib.mapAttrs (_: vm: {
          serviceConfig = {
            Slice = "${slice.unit}.slice";
            MemoryMax = vm.memory;
            OOMScoreAdjust = slice.oomScoreAdjust;
            ExecCondition = lib.getExe vm.admission;
          };
        }) vms;
      })
    ]
  );
}
