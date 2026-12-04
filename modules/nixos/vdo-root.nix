{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.vdoRoot;
  # Named after its role, not the host, so a rename never touches the disk.
  vg = "system";
  vdoPath = lib.makeBinPath [
    pkgs.lvm2_vdo
    pkgs.vdo
  ];
in
{
  options.vdoRoot = {
    enable = lib.mkEnableOption "an ESP and a VDO-backed XFS root on one disk";
    device = lib.mkOption {
      type = lib.types.str;
      description = "Stable path of the whole disk, below /dev/disk/by-id.";
    };
    virtualSize = lib.mkOption {
      type = lib.types.str;
      example = "768G";
      description = "Logical size of the VDO volume: the physical size times the expected savings.";
    };
  };

  config = lib.mkIf cfg.enable {
    disko.devices = {
      disk.main = {
        inherit (cfg) device;
        type = "disk";
        content = {
          type = "gpt";
          partitions = {
            esp = {
              size = "1G";
              type = "EF00";
              content = {
                type = "filesystem";
                format = "vfat";
                mountpoint = "/boot";
                mountOptions = [ "umask=0077" ];
              };
            };
            lvm = {
              size = "100%";
              content = {
                type = "lvm_pv";
                inherit vg;
              };
            };
          };
        };
      };

      lvm_vg.${vg} = {
        type = "lvm_vg";
        # TODO: replace this hook with a native lvm_type once disko supports
        # VDO. disko's LVM tools lack VDO, so the hook creates the volume group
        # and the VDO volume itself; disko's own steps then find both existing
        # and only format and mount the filesystem.
        preCreateHook = ''
          modprobe dm-vdo
          export PATH=${vdoPath}:$PATH
          readarray -t vdo_pvs < <(cat "$disko_devices_dir/lvm_${vg}")
          if ! vgdisplay ${vg} >/dev/null 2>&1; then
            vgcreate ${vg} "''${vdo_pvs[@]}"
          fi
          if ! lvdisplay ${vg}/root >/dev/null 2>&1; then
            lvcreate --yes --type vdo -l 100%FREE -V ${cfg.virtualSize} -n root ${vg}/vdopool
          fi
        '';
        lvs.root = {
          size = "100%FREE";
          content = {
            type = "filesystem";
            format = "xfs";
            # Discarding the whole logical size up front is slow on VDO.
            extraArgs = [ "-K" ];
            mountpoint = "/";
            mountOptions = [ "noatime" ];
          };
        };
      };
    };

    services.lvm.boot.vdo.enable = true;
    # LVM monitors the VDO pool through dmeventd and warns without it.
    services.lvm.dmeventd.enable = true;
  };
}
