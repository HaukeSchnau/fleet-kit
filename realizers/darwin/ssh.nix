# Compares a Mac's SSH with its share of fleet.json, without changing it: ../ssh-check.nix reads what
# nix-darwin grants, dials and pins. macOS's sshd_config, which nix-darwin leaves, reads
# ~/.ssh/authorized_keys and lets passwords in unless a setting of nix-darwin's turns them off.
{ config, lib, ... }:
let
  sshd = config.services.openssh;
  text = import ./sshd-config.nix lib sshd.extraConfig;
  # A setting's first value as sshd compares it: quotes off, any case.
  flag =
    key:
    let
      v = text.first key;
    in
    if v == null then null else lib.toLower (lib.removePrefix "\"" (lib.removeSuffix "\"" v));
  limits = {
    denyusers = "DenyUsers";
    denygroups = "DenyGroups";
    allowgroups = "AllowGroups";
  };
in
{
  imports = [ ../ssh-check.nix ];

  assertions = [
    {
      assertion = sshd.enable || config.fleetModel.self.ssh.logins == [ ];
      message = "fleet.json: ${config.fleetModel.host} declares logins, but its sshd is off";
    }
  ];

  fleetModel.ssh.observed = {
    logins = lib.mapAttrs (_: u: u.openssh.authorizedKeys.keys) (
      lib.filterAttrs (_: u: (u.openssh.authorizedKeys.keys or [ ]) != [ ]) config.users.users
    );
    allowUsers =
      let
        users = text.values "allowusers";
      in
      if users == [ ] then null else lib.concatMap (lib.splitString " ") users;
    sshd = {
      inherit (text) forced;
      passwords = flag "passwordauthentication" != "no" || flag "kbdinteractiveauthentication" != "no";
      homeKeys =
        flag "authorizedkeysfile" != "none"
        || !lib.elem (flag "authorizedkeyscommand") [
          null
          "none"
        ];
      # launchd listens for sshd, on port 22 whatever sshd_config says.
      ports = [ 22 ];
      limits =
        lib.attrValues (lib.filterAttrs (k: _: text.values k != [ ]) limits)
        ++ lib.optional (flag "pubkeyauthentication" == "no") "PubkeyAuthentication no"
        ++ lib.optional (
          !lib.elem (flag "authenticationmethods") [
            null
            "any"
          ]
        ) "AuthenticationMethods ${text.first "authenticationmethods"}";
      opaque = text.scoped;
    };
  };
}
