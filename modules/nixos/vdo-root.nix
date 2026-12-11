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
    trimAt = lib.mkOption {
      type = lib.types.str;
      default = "daily";
      example = "*-*-* 00:50:00";
      description = ''
        When the root is trimmed each day, in {manpage}`systemd.time(7)` calendar format. A trim
        on VDO unmaps every free block, so pick an hour clear of the host's backups and other
        heavy I/O, and after its garbage collection, whose deletions the trim then returns.
      '';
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

    # VDO frees a physical block only when the filesystem discards it. Until a trim, whatever a
    # deletion freed stays in use, so the pool fills while `df` shows room. The stock weekly
    # timer is masked rather than rescheduled: a running timer whose OnCalendar changes fires
    # the slot it missed since its last trigger at the switch, which would trim in the daytime.
    # Not persistent, so a trim missed while the host was down waits for the next night.
    # services.fstrim.enable = false still turns trimming off, fstrim.service included.
    systemd.timers = lib.mkIf config.services.fstrim.enable {
      fstrim.enable = false;
      vdo-trim = {
        description = "Trim the VDO root daily";
        wantedBy = [ "timers.target" ];
        timerConfig = {
          OnCalendar = cfg.trimAt;
          Unit = "fstrim.service";
          AccuracySec = "1min";
        };
      };
    };

    services.lvm.boot.vdo.enable = true;
    # LVM monitors the VDO pool through dmeventd and warns without it.
    services.lvm.dmeventd.enable = true;
  };
}
