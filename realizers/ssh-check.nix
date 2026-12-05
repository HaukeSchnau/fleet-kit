# Refuses a host whose SSH differs from its share of fleet.json: an account with keys that nothing
# declares, or a declared one with other keys; sshd's settings, where the platform reads them here
# (`observed.sshd`); a client that dials a fleet host at an address or port the model doesn't give it,
# or as an account that doesn't log in there; and a pinned key for a fleet host other than the model's.
# A host that declares no logins keeps its sshd to itself; its clients are still checked.
#
# It reads the build machines and known hosts itself, which NixOS and nix-darwin both have. A platform's
# module fills `fleetModel.ssh.observed` with what its sshd grants (./nixos/ssh.nix, ./darwin/ssh.nix),
# and a host's own modules add what its clients dial and pin elsewhere, such as a user's ssh_config.
{ config, lib, ... }:
let
  inherit (lib) mkOption types;
  inherit (config.fleetModel) host;
  ssh = config.fleetModel.self.ssh;
  seen = config.fleetModel.ssh.observed;

  # Base64 as Nix's build machines pin host keys. A key line is printable ASCII.
  sextets = lib.listToAttrs (
    lib.imap0 (i: c: lib.nameValuePair c i) (
      lib.stringToCharacters "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"
    )
  );
  fromBase64 =
    s:
    let
      values = map (c: sextets.${c}) (lib.filter (c: c != "=") (lib.stringToCharacters s));
      quads = lib.genList (i: lib.sublist (i * 4) 4 values) ((lib.length values + 3) / 4);
      bytes =
        q:
        let
          n = lib.foldl' (acc: v: acc * 64 + v) 0 (q ++ lib.genList (_: 0) (4 - lib.length q));
        in
        lib.take (lib.length q - 1) [
          (n / 65536)
          (lib.mod (n / 256) 256)
          (lib.mod n 256)
        ];
      char = i: builtins.fromJSON ''"\u${lib.fixedWidthString 4 "0" (lib.toHexString i)}"'';
    in
    lib.concatMapStrings char (lib.concatMap bytes quads);

  # A forced command as the model names it: the program without its directory, and its arguments.
  program =
    command:
    let
      words = lib.splitString " " command;
    in
    lib.concatStringsSep " " ([ (lib.last (lib.splitString "/" (lib.head words))) ] ++ lib.tail words);
  # An authorized_keys line or a public key: "<type> <key>" without the comment, the addresses `from`
  # allows, the command it forces and whether `restrict` turns sshd's other features off. Options may
  # quote spaces, as a command's arguments do.
  parse =
    line:
    let
      m = builtins.match ''((([^ "]|"[^"]*")+) )?((ssh|ecdsa|sk)-[^ ]+ [A-Za-z0-9+/]+=*)( .*)?'' line;
      options = if m == null || lib.elemAt m 1 == null then "" else lib.elemAt m 1;
      from = builtins.match ''(.*,)?from="([^"]*)".*'' options;
      command = builtins.match ''(.*,)?command="([^"]*)".*'' options;
      names = map (o: lib.toLower (lib.head (lib.splitString "=" o))) (
        lib.filter (o: o != "") (
          lib.splitString "," (
            lib.concatStrings (lib.filter builtins.isString (builtins.split ''"[^"]*"'' options))
          )
        )
      );
    in
    {
      key = if m == null then line else lib.elemAt m 3;
      from = if from == null then null else lib.splitString "," (lib.elemAt from 1);
      command = if command == null then null else program (lib.elemAt command 1);
      # Options after `restrict` may turn a feature back on, such as `pty`; `no-*` ones only narrow it.
      restrict =
        lib.elem "restrict" names
        && lib.all (
          n:
          lib.elem n [
            "restrict"
            "command"
            "from"
          ]
          || lib.hasPrefix "no-" n
        ) names;
    };
  # A pinned key as a line, or as Nix's base64 of one.
  pinned =
    k:
    (parse (
      if builtins.match "(ssh|ecdsa|sk)-.*" k == null then lib.removeSuffix "\n" (fromBase64 k) else k
    )).key;

  # "[address]:port", or the address alone on port 22, as known_hosts and Nix's hostName write them.
  endpoint =
    s:
    let
      m = builtins.match "\\[([^]]+)]:([0-9]+)" s;
    in
    if m == null then
      {
        address = s;
        port = 22;
      }
    else
      {
        address = lib.elemAt m 0;
        port = lib.toInt (lib.elemAt m 1);
      };

  onPort = port: address: if port == 22 then address else "[${address}]:${toString port}";
  # nix.buildMachines' hostName: an address, a port after a colon, options after a question mark.
  builder =
    m:
    let
      parts = builtins.match "([^:?]+)(:([0-9]+))?(\\?.*)?" m.hostName;
      port = if lib.elemAt parts 2 == null then null else lib.toInt (lib.elemAt parts 2);
    in
    {
      by = "nix.buildMachines";
      names = [ ];
      hostName = lib.elemAt parts 0;
      inherit port;
      user = m.sshUser or null;
      inFleet = false;
      pin = onPort (if port == null then 22 else port) (lib.elemAt parts 0);
    };
  builders = map (m: builder m // { key = m.publicHostKey or null; }) config.nix.buildMachines;
  dials =
    map (
      b:
      removeAttrs b [
        "pin"
        "key"
      ]
    ) builders
    ++ seen.dials;
  pins =
    lib.mapAttrsToList
      (name: k: {
        by = "programs.ssh.knownHosts.${name}";
        names = if k.hostNames == [ ] then [ name ] else k.hostNames;
        key =
          if k.publicKey != null then
            k.publicKey
          else
            lib.removeSuffix "\n" (builtins.readFile k.publicKeyFile);
        inFleet = false;
      })
      (
        lib.filterAttrs (
          _: k: k.publicKey != null || k.publicKeyFile != null
        ) config.programs.ssh.knownHosts
      )
    ++ map (b: {
      inherit (b) by key;
      names = [ b.pin ];
      inFleet = false;
    }) (lib.filter (b: b.key != null) builders)
    ++ seen.pins;

  peerBy = pred: lib.findFirst pred null ssh.hosts;
  declared = lib.listToAttrs (map (l: lib.nameValuePair l.name l) ssh.logins);
  by = l: l.instance or "host:${host}";
  show = builtins.toJSON;

  allowUsers = if seen.allowUsers == null then [ ] else seen.allowUsers;
  allowed = u: seen.allowUsers == null || lib.elem u allowUsers;
  loginProblems =
    lib.concatLists (
      lib.mapAttrsToList (
        name: lines:
        let
          l = declared.${name};
          got = lib.sort (a: b: a.key < b.key) (map parse lines);
          want = lib.sort (a: b: a.key < b.key) (
            map (g: {
              key = (parse g.line).key;
              from = g.from or null;
              command = g.command or null;
              restrict = g ? command;
            }) l.keys
          );
        in
        if !(declared ? ${name}) then
          [
            "${host} gives ${name} SSH keys${lib.optionalString (allowed name) " and its sshd lets it in"}, which nothing on ${host} declares"
          ]
        else
          lib.optional (
            got != want
          ) "${by l} declares ${name}'s keys as ${show want}, but ${host} gives it ${show got}"
      ) seen.logins
    )
    ++ map (u: "${host}'s sshd allows ${u}, which nothing on ${host} declares") (
      lib.filter (u: !(declared ? ${u}) && !(seen.logins ? ${u})) allowUsers
    );
  missing = lib.concatMap (
    l:
    lib.optional (
      !(seen.logins ? ${l.name}) && l.keys != [ ]
    ) "${by l} declares ${l.name}, which no key logs in as on ${host}"
    ++ lib.optional (!allowed l.name) "${by l} declares ${l.name}, but ${host}'s sshd doesn't let it in"
  ) ssh.logins;

  # sshd's own settings, where the platform reads them while evaluating; NixOS asks sshd itself while
  # it builds the system (./sshd-check.py).
  sshd = seen.sshd;
  sshdProblems = lib.optionals (sshd != null) (
    map
      (
        l:
        let
          got = if sshd.forced ? ${l.name} then program sshd.forced.${l.name} else null;
        in
        "${by l} declares that ${l.name} runs ${l.command or "what it asks"}, but ${host}'s sshd runs ${
          if got == null then "what it asks" else got
        }"
      )
      (
        lib.filter (
          l: (l.command or null) != (if sshd.forced ? ${l.name} then program sshd.forced.${l.name} else null)
        ) ssh.logins
      )
    ++ map (u: "${host}'s sshd forces a command for ${u}, which nothing on ${host} declares") (
      lib.filter (u: !(declared ? ${u})) (lib.attrNames sshd.forced)
    )
    ++
      lib.optional (lib.unique sshd.ports != [ ssh.port ])
        "${host}'s sshd listens on ${toString (lib.sort lib.lessThan (lib.unique sshd.ports))}, but fleet.json says port ${toString ssh.port}"
    ++ map (s: "${host}'s sshd limits who logs in with ${s}, which fleet.json doesn't say") sshd.limits
    ++ map (o: "${host}'s sshd sets ${o}, which the check can't compare with fleet.json") sshd.opaque
    ++
      lib.optional (sshd.passwords != ssh.passwords)
        "${host}'s sshd ${if sshd.passwords then "lets" else "keeps"} passwords ${
          if sshd.passwords then "in" else "out"
        }, but fleet.json says passwords = ${lib.boolToString ssh.passwords}"
    ++
      lib.optional (sshd.homeKeys != ssh.homeKeys)
        "${host}'s sshd ${
          if sshd.homeKeys then "takes" else "ignores"
        } keys outside the switch, such as ~/.ssh/authorized_keys, but fleet.json says homeKeys = ${lib.boolToString ssh.homeKeys}"
  );

  dialProblems = lib.concatMap (
    d:
    let
      byName = peerBy (p: lib.any (n: lib.elem n p.names) d.names);
      byAddress = peerBy (p: lib.elem d.hostName p.addresses);
      p = if byName != null then byName else byAddress;
      port = if d.port == null then 22 else d.port;
      what = "${d.by} dials ${lib.concatMapStrings (n: "${n} ") d.names}${
        lib.optionalString (d.names != [ ]) "at "
      }${d.hostName}:${toString port}";
    in
    lib.optional (p == null && d.inFleet) "${what}, which is no fleet host's address"
    ++ lib.optionals (p != null) (
      lib.optional (
        !lib.elem d.hostName p.addresses
      ) "${what}, which isn't one of ${p.host}'s addresses ${show p.addresses}"
      ++ lib.optional (port != p.port) "${what}, but ${p.host}'s sshd listens on ${toString p.port}"
      ++ lib.optional (
        d.user != null && !lib.elem d.user p.logins
      ) "${what} as ${d.user}, who doesn't log in on ${p.host}"
    )
  ) dials;

  pinProblems = lib.concatMap (
    pin:
    let
      key = pinned pin.key;
      for = lib.filter (p: p ? hostKey) (
        lib.unique (
          lib.concatMap (
            name:
            let
              e = endpoint name;
            in
            lib.filter (p: lib.elem e.address p.addresses && e.port == p.port) ssh.hosts
          ) pin.names
        )
      );
      named = lib.concatStringsSep " " pin.names;
    in
    lib.optional (
      pin.inFleet && for == [ ]
    ) "${pin.by} pins ${named}, which names no fleet host with a host key"
    ++ map (p: "${pin.by} pins ${p.host} (${named}) as ${key}, but fleet.json gives ${p.hostKey}") (
      lib.filter (p: p.hostKey != key) for
    )
    # A service's own SSH server, as known_hosts names it.
    ++
      map
        (
          s:
          "${pin.by} pins ${s.instance}'s SSH server (${named}) as ${key}, but fleet.json gives ${s.hostKey}"
        )
        (
          lib.filter (
            s: s.hostKey != key && lib.any (n: lib.elem n (map (onPort s.port) s.names)) pin.names
          ) (ssh.servers or [ ])
        )
  ) pins;

  dial = types.submodule {
    options = {
      by = mkOption {
        type = types.str;
        description = "What dials, for the message.";
      };
      names = mkOption {
        type = types.listOf types.str;
        default = [ ];
        description = "The names it dials by, such as a client alias.";
      };
      hostName = mkOption { type = types.str; };
      port = mkOption {
        type = types.nullOr types.port;
        default = null;
      };
      user = mkOption {
        type = types.nullOr types.str;
        default = null;
      };
      inFleet = mkOption {
        type = types.bool;
        default = false;
        description = "It means to reach a fleet host, so dialing none is an error.";
      };
    };
  };
  pin = types.submodule {
    options = {
      by = mkOption { type = types.str; };
      names = mkOption {
        type = types.listOf types.str;
        description = "What known_hosts names: addresses, as `[address]:port` off port 22.";
      };
      key = mkOption {
        type = types.str;
        description = "The public key, as a line or as base64 of one.";
      };
      inFleet = mkOption {
        type = types.bool;
        default = false;
        description = "It means to pin a fleet host, so naming none is an error.";
      };
    };
  };
in
{
  options.fleetModel.ssh.observed = {
    logins = mkOption {
      type = types.attrsOf (types.listOf types.str);
      default = { };
      description = "Each account with keys that may log in, and their authorized_keys lines.";
    };
    allowUsers = mkOption {
      type = types.nullOr (types.listOf types.str);
      default = null;
      description = "The accounts sshd lets in, or null when it doesn't limit them.";
    };
    sshd = mkOption {
      default = null;
      description = "sshd's settings as the platform reads them while evaluating; null where it checks them otherwise.";
      type = types.nullOr (
        types.submodule {
          options = {
            forced = mkOption {
              type = types.attrsOf types.str;
              default = { };
              description = "Accounts that sshd runs one command for, whatever the client asks, and the command.";
            };
            ports = mkOption {
              type = types.listOf types.port;
              description = "The ports sshd listens on.";
            };
            limits = mkOption {
              type = types.listOf types.str;
              default = [ ];
              description = "Settings beside AllowUsers that limit who logs in, such as DenyUsers.";
            };
            opaque = mkOption {
              type = types.listOf types.str;
              default = [ ];
              description = "Access settings the check can't compare with the model, such as ones in a Match block.";
            };
            passwords = mkOption {
              type = types.bool;
              description = "sshd lets passwords in.";
            };
            homeKeys = mkOption {
              type = types.bool;
              description = "sshd takes keys the switch doesn't write, such as ~/.ssh/authorized_keys.";
            };
          };
        }
      );
    };
    dials = mkOption {
      type = types.listOf dial;
      default = [ ];
      description = "What the host's clients dial besides its build machines: aliases, services' own connections.";
    };
    pins = mkOption {
      type = types.listOf pin;
      default = [ ];
      description = "Host keys its clients pin besides the known hosts and build machines.";
    };
  };

  # What sshd lets in, where the host declares logins; what its clients dial and pin, everywhere.
  config.assertions =
    map
      (message: {
        assertion = false;
        message = "fleet.json: ${message}";
      })
      (
        lib.optionals (ssh.logins != [ ]) (loginProblems ++ missing ++ sshdProblems)
        ++ dialProblems
        ++ pinProblems
      );
}
