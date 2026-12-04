# Realizes how a Mac's Nix gets and builds things from its share of fleet.json, as ../nixos/nix.nix does on
# NixOS: the caches it substitutes from and the keys it trusts, its trusted users, how many builds it runs
# and with how many cores, its sandbox, the free space it keeps, its scheduled garbage collection, its
# features, the machines it sends builds to and how long it waits for them to answer, the key it signs
# builds with for the cache it publishes into, and the hook that queues every build for that cache when the
# model says so. Nothing changes until `fleetModel.nix.realize` turns it on.
#
# Either way ../nix-check.nix refuses a Mac whose Nix differs from the model while it evaluates. Where the
# realizer runs, the system's build also asks Nix what the generated nix.conf and machines file amount to
# (../nixos/nix-conf-check.py), and fails when that differs.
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
        python3 ${../nixos/nix-conf-check.py} ${config.nix.package}/bin/nix ${config.system.build.etc}/etc "$expectedPath"
        touch $out
      '';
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

  options.fleetModel.nix.realize = mkOption {
    type = types.bool;
    default = false;
    description = "Make the Mac's Nix what fleet.json says, instead of only checking it.";
  };

  config = lib.mkIf (cfg.realize && config.fleetModel.self ? nix) {
    assertions = map (b: {
      assertion = cfg.keyFiles ? ${b.key};
      message = "fleet.json: ${host} logs in to ${b.address} with ${b.key}; set fleetModel.nix.keyFiles.${b.key} to where it keeps it";
    }) model.builders;

    # nix-darwin has no system.checks; a build input of the system fails its build all the same.
    system.systemBuilderArgs.fleetNixCheck = nixConfCheck;

    nix.settings = {
      # nix-darwin adds cache.nixos.org, its key and root itself; the model's lists are the whole lists.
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
  };
}
