# Realizes a Mac's SSH from its share of fleet.json, as ../nixos/ssh.nix does on NixOS: sshd lets in only
# the accounts that log in, with only the keys the model gives them, and passwords and keys in home
# directories only when the model says so. Its clients pin every fleet host's key, and the accounts that
# dial reach every host by its names. Nothing changes until `fleetModel.ssh.realize` turns it on.
#
# Either way ../ssh-check.nix compares the keys, clients and pins with the model while the Mac evaluates.
# macOS's own sshd_config, which nix-darwin leaves, reads ~/.ssh/authorized_keys and lets passwords in
# unless a setting of nix-darwin's turns them off, and no switch sees it. So where the realizer runs, the
# end of each activation asks the Mac's sshd itself what it does for each account and fails when that
# differs from the model, and a deploy goes back. It runs the script NixOS's build runs
# (../sshd-check.py); its expected file says how a Mac's sshd differs. Elsewhere the check reads only
# nix-darwin's sshd_config text (./sshd-config.nix).
{
  config,
  lib,
  pkgs,
  ...
}:
let
  inherit (config.fleetModel) host;
  cfg = config.fleetModel.ssh;
  ssh = config.fleetModel.self.ssh;
  sshd = config.services.openssh;
  text = import ./sshd-config.nix lib sshd.extraConfig;
  # A setting's first value as sshd compares it: quotes off, any case.
  flag =
    key:
    let
      v = text.first key;
      unquoted = builtins.match "\"(.*)\"|'(.*)'|(.*)" v;
    in
    if v == null then null else lib.toLower (lib.findFirst (x: x != null) "" unquoted);
  limits = {
    denyusers = "DenyUsers";
    denygroups = "DenyGroups";
    allowgroups = "AllowGroups";
  };
  yesNo = b: if b then "yes" else "no";
  root = lib.any (l: l.name == "root") ssh.logins;
  onPort = port: address: if port == 22 then address else "[${address}]:${toString port}";
  dialers = map (l: l.name) (lib.filter (l: l.dials) ssh.logins);
  pinned = lib.filter (p: p ? hostKey) ssh.hosts;

  # The command nix-darwin has sshd run for the keys it writes, and the user it runs as (its programs.ssh
  # module).
  authorizedKeys = config.environment.etc."ssh/sshd_config.d/101-authorized-keys.conf".text;
  setting = keyword: lib.head (builtins.match ".*${keyword} ([^\n]*)\n.*" authorizedKeys);
  # sshd's answer for each declared account, from each address it may log in from: its keys' `from`, or
  # else every fleet host's.
  ip = a: builtins.match "[0-9]+([.][0-9]+){3}|[0-9a-fA-F]*:[0-9a-fA-F:]*" a != null;
  fleetAddresses = lib.unique (lib.filter ip (lib.concatMap (p: p.addresses) ssh.hosts));
  addressesOf =
    l:
    if l.keys != [ ] && lib.all (g: g ? from) l.keys then
      lib.unique (lib.concatMap (g: g.from) l.keys)
    else if fleetAddresses != [ ] then
      fleetAddresses
    else
      [ "127.0.0.1" ];
  expected = pkgs.writeText "fleet-sshd-${host}.json" (
    builtins.toJSON {
      inherit host root;
      inherit (ssh) passwords homeKeys;
      # launchd listens for sshd, on port 22 whatever sshd_config says.
      port = 22;
      listens = false;
      # macOS's sshd_config includes sshd_config.d, which holds nix-darwin's files and macOS's own.
      followIncludes = true;
      managed = {
        command = setting "AuthorizedKeysCommand";
        user = setting "AuthorizedKeysCommandUser";
      };
      # nix-darwin's users.users lists only the accounts it makes, not macOS's; the global AllowUsers,
      # which the probes compare, names the declared ones only.
      others = [ ];
      local = lib.filter ip (lib.findFirst (p: p.host == host) { addresses = [ ]; } ssh.hosts).addresses;
      logins = map (l: {
        inherit (l) name;
        command = l.command or null;
        addrs = addressesOf l;
        keys = map (g: g.line) l.keys;
      }) ssh.logins;
    }
  );
in
{
  imports = [ ../ssh-check.nix ];

  options.fleetModel.ssh.realize = lib.mkOption {
    type = lib.types.bool;
    default = false;
    description = "Make sshd and the Mac's clients what fleet.json says, instead of only checking them.";
  };

  config = lib.mkMerge [
    (lib.mkIf cfg.realize {
      services.openssh = {
        enable = true;
        # Before anything else nix-darwin's file holds, since sshd takes the first value it reads. macOS's
        # sshd_config reads this file before its own AuthorizedKeysFile line.
        extraConfig = lib.mkBefore (
          ''
            PasswordAuthentication ${yesNo ssh.passwords}
            KbdInteractiveAuthentication ${yesNo ssh.passwords}
            PermitRootLogin ${if root then "prohibit-password" else "no"}
          ''
          + lib.optionalString (!ssh.homeKeys) ''
            AuthorizedKeysFile none
          ''
          # sshd refuses an empty AllowUsers.
          + lib.optionalString (ssh.logins != [ ]) ''
            AllowUsers ${lib.concatMapStringsSep " " (l: l.name) ssh.logins}
          ''
        );
      };

      users.users = lib.listToAttrs (
        map (
          l:
          lib.nameValuePair l.name {
            openssh.authorizedKeys.keys = map (g: g.line) (lib.filter (g: !(g ? command)) l.keys);
          }
        ) ssh.logins
      );

      programs.ssh = {
        knownHosts =
          lib.listToAttrs (
            map (
              p:
              lib.nameValuePair p.host {
                hostNames = map (onPort p.port) p.addresses;
                publicKey = p.hostKey;
              }
            ) pinned
          )
          # The SSH servers of the fleet's services.
          // lib.listToAttrs (
            map (
              s:
              lib.nameValuePair "${s.instance}:${s.endpoint}" {
                hostNames = map (onPort s.port) s.names;
                publicKey = s.hostKey;
              }
            ) ssh.servers
          );
        # Each host by its names, for the accounts that dial. The pins above refuse a host whose key
        # changed, so a first connection only adds addresses they don't name.
        extraConfig = lib.optionalString (dialers != [ ]) (
          lib.concatMapStrings (p: ''
            Match localuser ${lib.concatStringsSep "," dialers} originalhost ${lib.concatStringsSep "," p.names}
              HostName ${p.address}
              Port ${toString p.port}
              ForwardAgent ${if p.forwardAgent then "yes" else "no"}
              StrictHostKeyChecking accept-new
          '') ssh.hosts
        );
      };

      # Last, once /etc holds the new files: sshd reads them at its next connection, since launchd starts
      # one for each. A failure fails the activation.
      system.activationScripts.postActivation.text = lib.mkIf (ssh.logins != [ ]) (
        lib.mkOrder 2000 ''
          echo "checking sshd against fleet.json..." >&2
          ${pkgs.python3}/bin/python3 ${../sshd-check.py} /usr/sbin/sshd /etc/ssh/sshd_config ${expected}
        ''
      );
    })

    {
      assertions = [
        {
          assertion = sshd.enable == true || ssh.logins == [ ];
          message = "fleet.json: ${host} declares logins, but its sshd is off";
        }
      ];

      fleetModel.ssh.observed = {
        # nix-darwin writes both into the file the AuthorizedKeysCommand reads.
        logins =
          lib.mapAttrs
            (
              _: u:
              u.openssh.authorizedKeys.keys
              ++ map (f: "a key file ${toString f}") u.openssh.authorizedKeys.keyFiles
            )
            (
              lib.filterAttrs (
                _: u: u.openssh.authorizedKeys.keys != [ ] || u.openssh.authorizedKeys.keyFiles != [ ]
              ) config.users.users
            );
        allowUsers =
          let
            users = text.values "allowusers";
          in
          if users == [ ] then null else lib.concatMap (lib.splitString " ") users;
        # Where the realizer runs, the activation asks sshd itself.
        sshd = lib.mkIf (!cfg.realize) {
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
            # One key logs in alone where passwords don't.
            ++ lib.optional (
              !lib.elem (flag "authenticationmethods") (
                [
                  null
                  "any"
                ]
                ++ lib.optional (!ssh.passwords) "publickey"
              )
            ) "AuthenticationMethods ${text.first "authenticationmethods"}";
          opaque = text.scoped;
        };
      };
    }
  ];
}
