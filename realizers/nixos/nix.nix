# Realizes how a host's Nix gets and builds things from its share of fleet.json: the caches it
# substitutes from and the keys it trusts, its trusted users, how many builds it runs and with how many
# cores, whether they may lock memory, its sandbox, the free space it keeps, its scheduled garbage
# collection (the schedule stays the host's own), its features, the machines it sends builds to and how
# long it waits for them to answer, the key it signs builds with for the cache it publishes into, and the
# hook that queues every build for that cache when the model says so. Nothing changes until
# `fleetModel.nix.realize` turns it on.
#
# Either way, a host whose Nix differs from the model fails while it evaluates (../nix-check.nix, and this
# module for whether builds may lock memory), and ./nix-conf-check.py asks Nix what the generated nix.conf
# and machines file amount to while the system builds, and fails it when that differs.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  inherit (lib) mkOption types;
  inherit (config.fleetModel) host;
  cfg = config.fleetModel.nix;
  model = config.fleetModel.self.nix;
  waits = lib.filter (b: b ? connectTimeout) model.builders;
  expected = {
    inherit host;
    substituters = map (c: c.url) model.substituters;
    keys = map (c: c.key) model.substituters;
    inherit (model)
      trustedUsers
      maxJobs
      cores
      sandbox
      ;
    minFree = model.minFree or null;
    maxFree = model.maxFree or null;
    features = model.features or null;
    signing = lib.optional (model ? publishes) cfg.signingKeyFile;
    hook = if model.publishes.onBuild or false then cfg.postBuildHook else "";
    builders = map (b: b // { keyFile = cfg.keyFiles.${b.key} or null; }) model.builders;
  };
  nixConfCheck =
    pkgs.runCommand "fleet-nix-${host}"
      {
        nativeBuildInputs = [ pkgs.python3 ];
        expected = builtins.toJSON expected;
        passAsFile = [ "expected" ];
      }
      ''
        python3 ${./nix-conf-check.py} ${config.nix.package}/bin/nix ${config.system.build.etc}/etc "$expectedPath"
        touch $out
      '';
  # Builds inherit the daemon's limits. Where builds may lock memory, they get no limit and the builds
  # class's ceiling bounds what they lock. A limit counts every mapping a locking process makes, such as
  # the stacks and malloc arenas QEMU reserves for its threads: a QEMU with 256 MiB of guest memory
  # counted 745 MiB locked with 390 resident, so a limit near what the VMs use would fail their later
  # allocations.
  lockLimit = config.systemd.services.nix-daemon.serviceConfig.LimitMEMLOCK or null;
  lockMemory = if model.lockMemory or false then "infinity" else null;
  # systemd takes the last of several settings and ignores blank ones, as ./slices.nix reads them.
  daemonSlice = lib.findFirst (slice: slice != "") "system.slice" (
    lib.reverseList (lib.toList (config.systemd.services.nix-daemon.serviceConfig.Slice or [ ]))
  );
  # ./slices.nix makes it from the model's builds class.
  buildsSlice =
    let
      unit = config.fleetModel.slices.builds.unit or null;
    in
    if unit == null then "no builds class" else "${unit}.slice";
  machine = b: {
    protocol = "ssh-ng";
    hostName =
      (if b.port == 22 then b.address else "${b.address}:${toString b.port}")
      + lib.optionalString (b ? program) "?remote-program=${b.program}";
    sshUser = b.user;
    sshKey = cfg.keyFiles.${b.key} or null;
    inherit (b) systems maxJobs speedFactor;
    supportedFeatures = b.features;
    publicHostKey = b.publicHostKey or null;
  };
in
{
  imports = [ ../nix-check.nix ];

  options.fleetModel.nix = {
    realize = mkOption {
      type = types.bool;
      default = false;
      description = "Make the host's Nix what fleet.json says, instead of only checking it.";
    };
  };

  config = lib.mkMerge [
    {
      system.checks = lib.optional (config.fleetModel.self ? nix) nixConfCheck;
      assertions = lib.optionals (config.fleetModel.self ? nix) [
        {
          assertion = (if lockLimit == null then null else toString lockLimit) == lockMemory;
          message = "fleet.json: ${host}'s Nix lets builds lock ${
            if lockLimit == null then "8 MiB, the kernel's default" else "LimitMEMLOCK=${toString lockLimit}"
          }; fleet.json says ${if lockMemory == null then "8 MiB" else "as much as their class holds"}";
        }
        {
          assertion = lockMemory == null || daemonSlice == buildsSlice;
          message = "fleet.json: ${host}'s builds may lock memory, which only their class bounds, but nix-daemon runs in ${daemonSlice}, not in ${buildsSlice}";
        }
      ];
    }
    (lib.mkIf (cfg.realize && config.fleetModel.self ? nix) {
      assertions = map (b: {
        assertion = cfg.keyFiles ? ${b.key};
        message = "fleet.json: ${host} logs in to ${b.address} with ${b.key}; set fleetModel.nix.keyFiles.${b.key} to where it keeps it";
      }) model.builders;

      nix.settings = {
        # NixOS adds cache.nixos.org, its key and root itself, and gives each CPU's features; the model's
        # lists are the whole lists.
        substituters = lib.mkForce (map (c: c.url) model.substituters);
        trusted-public-keys = lib.mkForce (map (c: c.key) model.substituters);
        trusted-users = lib.mkForce model.trustedUsers;
        max-jobs = model.maxJobs;
        inherit (model) cores sandbox;
      }
      // lib.optionalAttrs (model ? minFree) { min-free = model.minFree; }
      // lib.optionalAttrs (model ? maxFree) { max-free = model.maxFree; }
      // lib.optionalAttrs (model ? features) { system-features = lib.mkForce model.features; }
      // lib.optionalAttrs (model ? publishes) { secret-key-files = [ cfg.signingKeyFile ]; }
      // lib.optionalAttrs (model.publishes.onBuild or false) { post-build-hook = cfg.postBuildHook; };

      systemd.services.nix-daemon.serviceConfig = lib.mkIf (lockMemory != null) {
        LimitMEMLOCK = lockMemory;
      };

      nix.distributedBuilds = model.builders != [ ];
      nix.buildMachines = map machine model.builders;

      # The daemon's SSH, which runs as root, gives up on a builder with a timeout after that many seconds,
      # and Nix builds the derivation elsewhere.
      programs.ssh.extraConfig = lib.mkIf (waits != [ ]) (
        lib.concatMapStrings (b: ''
          Match localuser root host ${b.address}
            ConnectTimeout ${toString b.connectTimeout}
        '') waits
      );

      nix.gc = lib.mkIf (model ? gc) {
        automatic = true;
        options = "--delete-older-than ${model.gc.keep}";
      };
    })
  ];
}
