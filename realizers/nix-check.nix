# Refuses a host whose Nix differs from its share of fleet.json while it evaluates: a substituter or a
# trusted key the model doesn't declare, or one it declares missing; other trusted users, build limits,
# free-space thresholds, sandbox or features; a build machine other than the model's builders, in their
# order, with their systems, jobs, speed, features and account; a scheduled collection that keeps other
# generations; a host that signs its builds for a cache, or publishes into one, other than the model
# says; and a hook after each build other than the one that queues builds for the cache, where the model
# says every build goes there.
#
# It reads Nix's own options, which NixOS and nix-darwin both have, and refuses raw nix.conf lines
# (`nix.extraOptions`) and a `builders` setting, which it can't follow. On NixOS ./nixos/nix-conf-check.py
# also asks Nix what the generated nix.conf amounts to while the system builds. What a host's modules
# publish outside Nix's options, such as a command that copies builds into a cache, they add to
# `fleetModel.nix.observed`.
{ config, lib, ... }:
let
  inherit (lib) mkOption types;
  inherit (config.fleetModel) host;
  cfg = config.fleetModel.nix;
  model = config.fleetModel.self.nix or null;
  s = config.nix.settings;
  setting = name: s.${name} or null;
  # A list setting with its extra- twin, which Nix appends.
  listed = name: lib.toList (s.${name} or [ ]) ++ lib.toList (s."extra-${name}" or [ ]);
  same = a: b: lib.sort lib.lessThan (lib.unique a) == lib.sort lib.lessThan (lib.unique b);
  show = xs: if xs == [ ] then "none" else lib.concatStringsSep ", " (map toString xs);
  urls = map (c: c.url) model.substituters;

  # nix.buildMachines' hostName: an address, a port after a colon, the remote program after a question mark.
  parseHost =
    hostName:
    let
      parts = lib.splitString "?" hostName;
      base = lib.head parts;
      v6 = builtins.match "[[](.*)[]](:([0-9]+))?" base;
      v4 = builtins.match "([^:]*)(:([0-9]+))?" base;
      m = if v6 != null then v6 else v4;
      query = builtins.match "remote-program=(.*)" (lib.concatStringsSep "?" (lib.tail parts));
    in
    {
      address = if m == null then base else lib.elemAt m 0;
      port = if m == null || lib.elemAt m 2 == null then 22 else lib.toInt (lib.elemAt m 2);
      program = if query == null then null else lib.head query;
      options = lib.length parts > 1 && query == null;
    };
  # A build machine as the model describes one.
  observedMachine =
    m:
    parseHost m.hostName
    // {
      protocol = m.protocol or null;
      user = m.sshUser or null;
      # As both platforms write the machines file: `system` alone when it is set.
      systems = if (m.system or null) != null then [ m.system ] else m.systems or [ ];
      maxJobs = m.maxJobs or 1;
      speedFactor = m.speedFactor or 1;
      features = lib.sort lib.lessThan (m.supportedFeatures or [ ]);
      mandatory = m.mandatoryFeatures or [ ];
    };
  modelMachine = b: {
    protocol = "ssh-ng";
    inherit (b)
      address
      port
      user
      systems
      maxJobs
      speedFactor
      ;
    program = b.program or null;
    options = false;
    features = lib.sort lib.lessThan b.features;
    mandatory = [ ];
  };
  machines = map observedMachine config.nix.buildMachines;
  describe =
    m:
    "${lib.optionalString (m.user != null) "${m.user}@"}${m.address}:${toString m.port}${
      lib.optionalString (m.program != null) " running ${m.program}"
    } for ${show m.systems}, ${toString m.maxJobs} at once, speed ${toString m.speedFactor}, features ${show m.features}";
  keyMismatches = lib.filter (
    pair:
    let
      key = pair.b.key;
    in
    cfg.keyFiles ? ${key} && (pair.m.sshKey or null) != cfg.keyFiles.${key}
  ) (lib.zipListsWith (m: b: { inherit m b; }) config.nix.buildMachines model.builders);

  signs = listed "secret-key-files";
  raw = lib.filter (l: builtins.match "[[:space:]]*(#.*)?" l == null) (
    lib.splitString "\n" config.nix.extraOptions
  );
  hook = setting "post-build-hook";
  onBuild = model.publishes.onBuild or false;
  minFree = setting "min-free";
  maxFree = setting "max-free";
  check = assertion: message: {
    inherit assertion;
    message = "fleet.json: ${host}'s Nix ${message}";
  };
in
{
  options.fleetModel.nix = {
    signingKeyFile = mkOption {
      type = types.nullOr types.str;
      default = null;
      description = "The secret half of the key the host signs its builds with, when it publishes into a cache.";
    };
    postBuildHook = mkOption {
      type = types.nullOr types.str;
      default = null;
      description = ''
        The program Nix runs after each build, which queues the build for the cache, when the host
        publishes every build it makes (fleet.json's `publishes.onBuild`). Nix stops starting builds
        once it fails, and waits for it, so it only queues.
      '';
    };
    keyFiles = mkOption {
      type = types.attrsOf types.str;
      default = { };
      description = ''
        Where this host keeps the private half of each fleet key its builds log in with, by the key's
        name. Builders whose key has no file here aren't checked for it.
      '';
    };
    observed.publishes = mkOption {
      type = types.listOf (
        types.submodule {
          options = {
            by = mkOption {
              type = types.str;
              description = "What publishes, for the message.";
            };
            url = mkOption {
              type = types.str;
              description = "The cache it publishes into, as a substituter names it.";
            };
          };
        }
      );
      default = [ ];
      description = "What the host's modules copy builds into a cache with, outside Nix's own options.";
    };
  };

  config.assertions = lib.optionals (model != null) (
    [
      (check (
        setting "substituters" == urls && (s.extra-substituters or [ ]) == [ ]
      ) "substitutes from ${show (listed "substituters")}; fleet.json gives ${show urls}, in that order")
      (check (lib.subtractLists urls (listed "trusted-substituters") == [ ])
        "lets users add the substituters ${show (lib.subtractLists urls (listed "trusted-substituters"))}, which fleet.json doesn't declare"
      )
      (check (same (listed "trusted-public-keys") (map (c: c.key) model.substituters))
        "trusts the keys ${show (listed "trusted-public-keys")}; fleet.json gives its substituters' ${
          show (map (c: c.key) model.substituters)
        }"
      )
      (check (same (listed "trusted-users") model.trustedUsers) "trusts the users ${show (listed "trusted-users")}; fleet.json gives ${show model.trustedUsers}")
      (check (setting "max-jobs" == model.maxJobs)
        "builds ${toString (setting "max-jobs")} derivations at once; fleet.json gives ${toString model.maxJobs}"
      )
      (check (
        (if s ? cores then s.cores else 0) == model.cores
      ) "gives each build ${toString (setting "cores")} cores; fleet.json gives ${toString model.cores}")
      (check (setting "sandbox" == model.sandbox)
        "builds with sandbox ${builtins.toJSON (setting "sandbox")}; fleet.json gives ${builtins.toJSON model.sandbox}"
      )
      (check (minFree == (model.minFree or null) && maxFree == (model.maxFree or null))
        "collects garbage below ${builtins.toJSON minFree} bytes free up to ${builtins.toJSON maxFree}; fleet.json gives ${
          builtins.toJSON (model.minFree or null)
        } and ${builtins.toJSON (model.maxFree or null)}"
      )
      (check (config.nix.gc.automatic == model ? gc)
        "${
          if config.nix.gc.automatic then "collects" else "doesn't collect"
        } garbage on a schedule; fleet.json says it ${
          if model ? gc then "keeps ${model.gc.keep}" else "doesn't"
        }"
      )
      (check (!(model ? gc) || config.nix.gc.options == "--delete-older-than ${model.gc.keep}")
        "collects garbage with \"${config.nix.gc.options}\"; fleet.json keeps ${model.gc.keep or "nothing"}"
      )
      (check (!(model ? features) || same (listed "system-features") model.features)
        "has the features ${show (listed "system-features")}; fleet.json gives ${show (model.features or [ ])}"
      )
      (check (config.nix.distributedBuilds == (model.builders != [ ]))
        "${
          if config.nix.distributedBuilds then "sends" else "doesn't send"
        } builds to other machines; fleet.json gives ${toString (lib.length model.builders)} builders"
      )
      (check (machines == map modelMachine model.builders)
        "sends builds to ${show (map describe machines)}; fleet.json gives ${
          show (map (b: describe (modelMachine b)) model.builders)
        }"
      )
      (check (raw == [ ])
        "has nix.conf lines the check can't follow: ${lib.concatStringsSep "; " raw}; set them in nix.settings"
      )
      (check (setting "builders" == null || (model.builders == [ ] && setting "builders" == ""))
        "sets builders to \"${toString (setting "builders")}\" itself, so it doesn't send builds to nix.buildMachines"
      )
      (check (!onBuild || (cfg.postBuildHook != null && cfg.postBuildHook != ""))
        "publishes every build into ${model.publishes.cache or "nothing"}; set fleetModel.nix.postBuildHook to the program that queues them"
      )
      (check (
        if onBuild then hook == cfg.postBuildHook else hook == null || hook == ""
      ) "runs ${if hook == null || hook == "" then "nothing" else toString hook} after every build; fleet.json says it ${
        if onBuild then "runs ${toString cfg.postBuildHook}, which queues it for ${model.publishes.cache}" else "runs nothing, which might copy it anywhere"
      }")
      (check (!(model ? publishes) || cfg.signingKeyFile != null)
        "publishes into ${
          model.publishes.cache or "nothing"
        }; set fleetModel.nix.signingKeyFile to the key it signs with"
      )
      (check (signs == lib.optional (model ? publishes) cfg.signingKeyFile)
        "${
          if signs != [ ] then "signs its builds with ${show signs}" else "signs nothing"
        }, but fleet.json says it ${
          if model ? publishes then
            "publishes into ${model.publishes.cache}${
              lib.optionalString (cfg.signingKeyFile != null) ", signed with ${cfg.signingKeyFile}"
            }"
          else
            "publishes nowhere"
        }"
      )
      (check (
        !(model ? publishes) || cfg.observed.publishes != [ ]
      ) "publishes into nothing, but fleet.json says it publishes into ${model.publishes.cache}")
    ]
    ++ map (
      pair:
      check false "logs in to ${pair.m.hostName} with ${
        if (pair.m.sshKey or null) == null then "no key" else pair.m.sshKey
      }, but holds ${pair.b.key} in ${cfg.keyFiles.${pair.b.key}}"
    ) keyMismatches
    ++ map (
      p:
      check (model ? publishes && p.url == model.publishes.url)
        "publishes into ${p.url} with ${p.by}, but fleet.json says it ${
          if model ? publishes then "publishes into ${model.publishes.url}" else "publishes nowhere"
        }"
    ) cfg.observed.publishes
  );
}
