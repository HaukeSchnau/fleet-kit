# Realizes a Mac's secrets from its share of fleet.json, as ../nixos/secrets.nix does on NixOS: sops-nix
# decrypts them from the Mac's copies of the fleet's secrets files, which hold only the keys the Mac and its
# services declare, with its SSH host key, which the copies are encrypted to and no other host can decrypt
# them with. Nothing changes until `fleetModel.secrets.realize` turns it on.
#
# A module that names a secrets file itself takes it from `fleetModel.secrets.sopsFiles`. Either way,
# ../secrets-check.nix refuses a Mac that reads a key the model doesn't give it.
{
  config,
  lib,
  ...
}:
let
  cfg = config.fleetModel.secrets;
  fleet = config.fleetModel.resolved.secrets or null;
  hostKeys = map (k: k.path) (lib.filter (k: k.type == "ed25519") config.services.openssh.hostKeys);
in
{
  imports = [ ../secrets-check.nix ];

  config = lib.mkIf (cfg.realize && fleet != null) {
    assertions = [
      {
        assertion = lib.elem cfg.identity hostKeys;
        message = "fleet.json: ${config.fleetModel.host} decrypts its secrets with ${cfg.identity}, which isn't one of sshd's ed25519 host keys (${lib.concatStringsSep ", " hostKeys})";
      }
    ];

    sops = {
      defaultSopsFile = cfg.sopsFiles.${fleet.default};
      defaultSopsFormat = "json";
      age = {
        sshKeyFile = cfg.identity;
        sshKeyPaths = [ ];
      };
      gnupg.sshKeyPaths = [ ];
      # sops also takes keys from ~/.ssh and its configuration directory below HOME. sops-nix empties HOME
      # itself on NixOS, but not on nix-darwin, whose activation runs with root's.
      environment.HOME = "/var/empty";
    };
  };
}
