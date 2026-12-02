# Refuses a host that reads a sops key its share of fleet.json doesn't give it, while it evaluates: a
# sops-nix secret (templates read those too), or a key a module reads outside sops-nix and adds to
# `fleetModel.secrets.observed`, such as a decryption at runtime or a grant that lets a service read every
# key below a prefix. It also refuses a secret read from a file that is neither one of the fleet's
# secrets files nor the host's copy of one, and, where ./nixos/secrets.nix or ./darwin/secrets.nix
# realizes the host's secrets, sops-nix decrypting with anything but the host's SSH host key, or from
# anything but its copies.
#
# Which keys a copy holds and whom it is encrypted to, the repository checks against fleet.json (the
# copies are encrypted, so evaluation can't read them); sops-nix's own check at build time fails a secret
# whose key its file lacks.
{
  config,
  lib,
  options,
  ...
}:
let
  inherit (lib) mkOption types;
  inherit (config.fleetModel) host;
  cfg = config.fleetModel.secrets;
  fleet = config.fleetModel.resolved.secrets or null;
  self = config.fleetModel.self;
  copies = self.secretFiles or { };
  hasSops = options ? sops;

  # A key is given when the host's copy of its file holds it, or a prefix above it; a prefix only by a
  # prefix above it.
  gives =
    file: key:
    lib.any (k: k == key || (lib.hasSuffix "/" k && lib.hasPrefix k key)) (copies.${file}.keys or [ ]);
  show = file: key: if file == fleet.default then key else "${file}:${key}";

  # The files the host may read from: its copies where its secrets are realized, else the fleet's files.
  readable =
    if cfg.realize then
      lib.mapAttrs (_: c: cfg.root + "/${c.path}") copies
    else
      lib.mapAttrs (_: f: cfg.root + "/${f.path}") fleet.files;
  # The file each secret reads from, by its content, which identifies it whatever path names it.
  hashOf = path: builtins.hashFile "sha256" path;
  byHash = lib.mapAttrs' (name: path: lib.nameValuePair (hashOf path) name) readable;
  fileOf = path: byHash.${hashOf path} or null;
in
{
  options.fleetModel.secrets = {
    root = mkOption {
      type = types.path;
      description = "The repository, which the paths of fleet.json's secrets are relative to.";
    };
    realize = mkOption {
      type = types.bool;
      default = false;
      description = "Decrypt the host's secrets from its copies with its SSH host key (./nixos/secrets.nix, ./darwin/secrets.nix), instead of only checking them.";
    };
    identity = mkOption {
      type = types.str;
      default = "/etc/ssh/ssh_host_ed25519_key";
      description = "The host's SSH host key, whose public half fleet.json gives as ssh.hostKey, which its copies are encrypted to.";
    };
    sopsFiles = mkOption {
      # Lazy, since a file the host reads no key of fails only once a module names it.
      type = types.lazyAttrsOf types.path;
      readOnly = true;
      description = ''
        The file the host reads each secrets file's keys from, by the file's name in fleet.json: its copy
        where its secrets are realized, else the file itself. Modules that name a secrets file name it here.
      '';
    };
    observed = mkOption {
      type = types.listOf (
        types.submodule {
          options = {
            by = mkOption {
              type = types.str;
              description = "What reads it.";
            };
            file = mkOption {
              type = types.nullOr types.str;
              default = null;
              description = "The secrets file, by its name in fleet.json; the default one when null.";
            };
            key = mkOption {
              type = types.str;
              description = "The key, or a prefix ending in / for every key below it.";
            };
          };
        }
      );
      default = [ ];
      description = "Keys the host's modules read outside sops-nix's secrets, which the check compares with the model too.";
    };
  };

  config = lib.mkIf (fleet != null) {
    fleetModel.secrets.sopsFiles =
      lib.mapAttrs (
        name: _:
        throw "fleet.json gives ${host} no key of the secrets file ${name}; declare the keys it reads"
      ) fleet.files
      // readable;

    assertions =
      lib.optionals hasSops (
        lib.mapAttrsToList (
          name: s:
          let
            file = fileOf s.sopsFile;
          in
          {
            assertion = file != null && gives file s.key;
            message =
              if file == null then
                "fleet.json: ${host}'s secret ${name} reads ${toString s.sopsFile}, which is ${
                  if cfg.realize then "not one of the host's copies" else "none of the fleet's secrets files"
                }"
              else
                "fleet.json: ${host} reads ${show file s.key} (sops secret ${name}), which the model doesn't give it; declare it for the host or its service";
          }
        ) config.sops.secrets
      )
      ++ map (o: {
        assertion = gives (if o.file == null then fleet.default else o.file) o.key;
        message = "fleet.json: ${host} reads ${
          show (if o.file == null then fleet.default else o.file) o.key
        } (${o.by}), which the model doesn't give it; declare it for the host or its service";
      }) cfg.observed
      ++ lib.optionals (hasSops && cfg.realize) [
        {
          assertion =
            copies ? ${fleet.default} && config.sops.defaultSopsFile == cfg.sopsFiles.${fleet.default};
          message = "fleet.json: ${host}'s sops-nix reads ${toString config.sops.defaultSopsFile} by default, not its copy of ${fleet.default}";
        }
        # With sshKeyFile, sops-nix decrypts with that key alone and skips keyFile and sshKeyPaths
        # (sops-install-secrets' main.go); the rest must not add keys of their own. keyFile stays unset
        # too: the host key is the only key on the host that opens its copies. sops also reads keys
        # from variables of its own, from ~/.ssh and from its user configuration directory: sops-nix sets
        # HOME to /var/empty itself in NixOS's activation script, and ./darwin/secrets.nix in sops'
        # environment, so nothing else there may set those, and NixOS's systemd units, which skip that,
        # stay off: sops-nix makes them for `useSystemdActivation`, and for the secrets users need when
        # systemd-sysusers or userborn makes the users.
        {
          assertion =
            config.sops.age.sshKeyFile == cfg.identity
            && config.sops.age.keyFile == null
            && config.sops.age.sshKeyPaths == [ ]
            && config.sops.gnupg.sshKeyPaths == [ ]
            && config.sops.gnupg.home == null
            && config.sops.age.sshKeyCmd == null
            && !((config.systemd.services or { }) ? sops-install-secrets)
            && !((config.systemd.services or { }) ? sops-install-secrets-for-users)
            && !lib.any (
              name:
              lib.hasPrefix "SOPS_" name
              || lib.elem name [
                "GNUPGHOME"
                "XDG_CONFIG_HOME"
              ]
              || (name == "HOME" && config.sops.environment.HOME != "/var/empty")
            ) (lib.attrNames config.sops.environment);
          message = "fleet.json: ${host}'s sops-nix decrypts with other keys than its SSH host key ${cfg.identity}";
        }
      ];
  };
}
