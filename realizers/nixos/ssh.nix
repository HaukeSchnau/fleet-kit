# Realizes a host's SSH from its share of fleet.json: sshd lets in only the accounts that log in, with
# only the keys the model gives them, and passwords and keys in home directories only when the model
# says so. Its clients pin every fleet host's key, and the accounts that dial reach every host by its
# names. A key with a forced command comes from the module that makes its account, which knows the
# program. A host's own SSH configuration stays until `fleetModel.ssh.realize` turns the realizer on.
#
# Either way, once the host declares logins, ../ssh-check.nix refuses a host whose keys, clients or
# pins differ from the model while it evaluates, and ../sshd-check.py asks sshd what it does for each
# declared account while the system builds, Match blocks and all, and fails it when that differs.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  inherit (config.fleetModel) host;
  ssh = config.fleetModel.self.ssh;
  sshd = config.services.openssh;
  # As known_hosts and ssh_config's Match name an address.
  onPort = port: address: if port == 22 then address else "[${address}]:${toString port}";
  dialers = map (l: l.name) (lib.filter (l: l.dials) ssh.logins);
  pinned = lib.filter (p: p ? hostKey) ssh.hosts;

  # sshd's answer for each declared account, from each address it may log in from: its keys'
  # `from`, or else every fleet host's.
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
  expected = {
    inherit host;
    inherit (ssh) port passwords homeKeys;
    # sshd opens its own socket; startWhenNeeded is refused below.
    listens = true;
    # NixOS writes no Include, and sshd would skip one whose files the build can't see.
    followIncludes = false;
    managed.file = "/etc/ssh/authorized_keys.d/%u";
    root = lib.any (l: l.name == "root") ssh.logins;
    local = lib.filter ip (lib.findFirst (p: p.host == host) { addresses = [ ]; } ssh.hosts).addresses;
    others = lib.subtractLists (map (l: l.name) ssh.logins) (lib.attrNames config.users.users);
    logins = map (l: {
      inherit (l) name;
      command = l.command or null;
      addrs = addressesOf l;
    }) ssh.logins;
  };
  sshdCheck =
    pkgs.runCommand "fleet-sshd-${host}"
      {
        nativeBuildInputs = [
          pkgs.python3
          sshd.package
        ];
        expected = builtins.toJSON expected;
        passAsFile = [ "expected" ];
      }
      ''
        ssh-keygen -q -t ed25519 -N "" -f key
        python3 ${../sshd-check.py} ${sshd.package}/bin/sshd ${
          config.environment.etc."ssh/sshd_config".source
        } "$expectedPath" key
        touch $out
      '';
in
{
  imports = [ ../ssh-check.nix ];

  options.fleetModel.ssh.realize = lib.mkOption {
    type = lib.types.bool;
    default = false;
    description = "Make sshd and the host's clients what fleet.json says, instead of only checking them.";
  };

  config = lib.mkMerge [
    (lib.mkIf config.fleetModel.ssh.realize {
      services.openssh = {
        enable = true;
        ports = [ ssh.port ];
        authorizedKeysInHomedir = ssh.homeKeys;
        settings = {
          PasswordAuthentication = ssh.passwords;
          KbdInteractiveAuthentication = ssh.passwords;
          PermitRootLogin = if lib.any (l: l.name == "root") ssh.logins then "prohibit-password" else "no";
          # sshd refuses an empty AllowUsers.
          AllowUsers = lib.mkIf (ssh.logins != [ ]) (map (l: l.name) ssh.logins);
        };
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
        knownHosts = lib.listToAttrs (
          map (
            p:
            lib.nameValuePair p.host {
              hostNames = map (onPort p.port) p.addresses;
              publicKey = p.hostKey;
            }
          ) pinned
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
    })

    {
      fleetModel.ssh.observed = {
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
        allowUsers = sshd.settings.AllowUsers;
      };

      system.checks = lib.optional (ssh.logins != [ ]) sshdCheck;

      # sshd -T shows sshd's own ListenAddress; a socket systemd holds would listen elsewhere unseen.
      assertions =
        lib.optional (ssh.logins != [ ] && sshd.startWhenNeeded) {
          assertion = false;
          message = "fleet.json: ${host}'s sshd starts from a socket, whose ports the check doesn't see";
        }
        ++ map (l: {
          assertion = config.users.users.${l.name}.isNormalUser || config.users.users.${l.name}.isSystemUser;
          message = "fleet.json: ${l.instance or "host:${host}"} declares ${l.name}, which has no account on ${host}";
        }) ssh.logins;
    }
  ];
}
