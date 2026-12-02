# Refuses a host whose Tailscale differs from its share of fleet.json while it evaluates.
#
# On NixOS: the client is on exactly when the host is on the tailnet, with a kernel tunnel and the units
# that join it and apply its settings; the tags its join asks for and the coordination server it joins,
# its MagicDNS name and whether it takes the tailnet's DNS and routes are the model's, at login and at
# every start (`tailscale set`); it has a key to join with exactly when the model says it joins with one;
# Caddy may fetch tailscaled's certificates exactly when a route has the host's MagicDNS name; and a host
# without the tailnet's DNS finds the others' names in /etc/hosts. It refuses what the model doesn't
# describe: other flags (advertised routes, an exit node, Tailscale SSH, an operator), daemon flags or
# variables, a peer relay, forwarding, an ephemeral key or one for another coordination server, and
# another unit that runs `tailscale up`, `set` or another command that changes the node, as far as its
# unit's text shows.
#
# On a Mac, which someone signs in by hand: nix-darwin's tailscaled exactly on a host on the tailnet that
# doesn't run Tailscale's app instead, and no override of the Mac's resolvers. Its tags and settings live in
# the client's state, which no switch sees.
{
  config,
  lib,
  options,
  ...
}:
let
  inherit (config.fleetModel) host;
  model = config.fleetModel.self.tailscale or null;
  control = config.fleetModel.resolved.tailnet.controlUrl or null;
  ts = config.services.tailscale;
  nixos = options.services.tailscale ? extraUpFlags;
  # A flag as `tailscale up` and `tailscale set` take it: --name=value, or --name alone for true.
  parse =
    flag:
    let
      m = builtins.match "--([a-z0-9-]+)(=(.*))?" flag;
    in
    if m == null then
      {
        name = flag;
        value = null;
        known = false;
      }
    else
      {
        name = lib.elemAt m 0;
        value = if lib.elemAt m 1 == null then "true" else lib.elemAt m 2;
        known = true;
      };
  tagList = value: lib.concatStringsSep "," (lib.sort lib.lessThan (lib.splitString "," value));
  # The failures of one command's flags against the flags fleet.json gives it, by name.
  compare =
    command: list: expected:
    let
      got = map parse list;
      names = map (f: f.name) got;
      value = f: if f.name == "advertise-tags" then tagList f.value else f.value;
    in
    map (n: "${command} gives --${n} more than once") (
      lib.unique (lib.filter (n: lib.count (x: x == n) names > 1) names)
    )
    ++ map (
      f:
      if f.known then
        "${command} takes --${f.name}, which fleet.json doesn't describe, so nothing checks what it does"
      else
        "${command} takes ${f.name}, which isn't a flag the check can read"
    ) (lib.filter (f: !(expected ? ${f.name})) got)
    ++ map (f: "${command} gives --${f.name}=${f.value}; fleet.json says ${expected.${f.name}}") (
      lib.filter (f: expected ? ${f.name} && value f != expected.${f.name}) got
    )
    ++ map (n: "${command} leaves out --${n}=${expected.${n}}, which fleet.json gives") (
      lib.filter (n: !(lib.elem n names)) (lib.attrNames expected)
    );
  settings = {
    hostname = model.name;
    accept-dns = lib.boolToString model.acceptDns;
    accept-routes = lib.boolToString model.acceptRoutes;
  };
  joinsWithKey = model.joins == "key";

  # NixOS's own units, which run the client's commands from the options above.
  own = [
    "tailscaled"
    "tailscaled-autoconnect"
    "tailscaled-set"
  ];
  commands = "up|set|login|logout|down|switch|lock|serve|funnel|web|drive";
  runsCommand =
    text:
    lib.any (
      line:
      builtins.match ".*(^|[/[:space:]\"'])tailscale[[:space:]]+(${commands})([[:space:]].*|$)" line
      != null
    ) (lib.splitString "\n" text);
  unitTexts =
    s:
    lib.filter builtins.isString (
      [
        (s.script or "")
        (s.preStart or "")
        (s.postStart or "")
        (s.reload or "")
        (s.preStop or "")
        (s.postStop or "")
      ]
      ++ lib.concatMap (k: lib.toList (s.serviceConfig.${k} or [ ])) [
        "ExecCondition"
        "ExecStartPre"
        "ExecStart"
        "ExecStartPost"
        "ExecReload"
        "ExecStop"
        "ExecStopPost"
      ]
    );
  # NixOS's tailscaled module sets these, from the options this check compares.
  daemonVariables = [
    "PORT"
    "FLAGS"
    "TS_PERMIT_CERT_UID"
    "TS_DISABLE_TAILDROP"
    "TS_NO_LOGS_NO_SUPPORT"
  ];
  variable = e: lib.head (lib.splitString "=" (lib.removePrefix "\"" e));
  tailscaled = config.systemd.services.tailscaled or { };
  # What each of NixOS's units does that the host needs.
  what = {
    tailscaled = "runs the client";
    tailscaled-set = "applies its name, DNS and routes at every start";
    tailscaled-autoconnect = "joins it with its key";
  };

  failures =
    if model == null then
      lib.optional ts.enable "Tailscale's client runs, but ${host} isn't on the tailnet"
    else if !nixos then
      lib.optional (
        ts.enable && model.app
      ) "nix-darwin runs tailscaled beside the Tailscale app ${host} runs, as fleet.json says"
      ++
        lib.optional (!ts.enable && !model.app)
          "${host} is on the tailnet, but nix-darwin's tailscaled is off; if it runs Tailscale's app, fleet.json says so (app)"
      ++
        lib.optional (ts.overrideLocalDns or false)
          "nix-darwin makes 100.100.100.100 the Mac's only resolver (overrideLocalDns), which fleet.json doesn't describe"
      ++ lib.optional joinsWithKey "${host} joins with a key its install mints, but nothing on a Mac uses one; give it the device's ID instead"
    else
      lib.optional (!ts.enable) "${host} is on the tailnet, but Tailscale's client is off"
      ++ lib.optionals ts.enable (
        map (unit: "${unit}.service is off, so nothing ${what.${unit}}") (
          lib.filter (unit: !(config.systemd.services.${unit}.enable or false)) (
            [
              "tailscaled"
              "tailscaled-set"
            ]
            ++ lib.optional joinsWithKey "tailscaled-autoconnect"
          )
        )
        ++
          lib.optional (ts.interfaceName == "userspace-networking")
            "tailscaled runs without a kernel tunnel (userspace-networking), so the tailnet doesn't reach ${host}'s services"
        ++ lib.optionals joinsWithKey (
          compare "tailscale up" ts.extraUpFlags (
            settings
            // (
              if control == null then
                { advertise-tags = tagList (lib.concatStringsSep "," model.tags); }
              else
                { login-server = control; }
            )
          )
        )
        ++ compare "tailscale set" ts.extraSetFlags settings
        ++ lib.optional (
          joinsWithKey && ts.authKeyFile == null
        ) "${host} joins with a key its install mints, but services.tailscale.authKeyFile is unset"
        ++ lib.optional (
          !joinsWithKey && ts.authKeyFile != null
        ) "someone signs ${host} in by hand, but it joins with the key at ${toString ts.authKeyFile}"
        ++
          lib.optional (ts.authKeyParameters.baseURL or null != null)
            "${host}'s key joins a control server at ${ts.authKeyParameters.baseURL}, which fleet.json doesn't describe"
        ++ lib.optional (
          ts.authKeyParameters.ephemeral or null == true
        ) "${host}'s key makes it an ephemeral node, which leaves the tailnet when it goes offline"
        ++
          lib.optional (ts.extraDaemonFlags != [ ])
            "tailscaled takes ${lib.concatStringsSep " " ts.extraDaemonFlags}, which fleet.json doesn't describe"
        ++
          lib.optional
            (
              !(lib.elem (ts.relayServerPort or null) [
                null
                ""
              ])
            )
            "${host} relays for other nodes on port ${toString ts.relayServerPort}, which fleet.json doesn't describe"
        ++
          lib.optional
            (lib.elem ts.useRoutingFeatures [
              "server"
              "both"
            ])
            "${host} forwards for the tailnet (useRoutingFeatures ${ts.useRoutingFeatures}), but fleet.json gives it no routes to advertise"
        ++ (
          let
            want = if model.certificate then config.services.caddy.user else null;
          in
          lib.optional (ts.permitCertUid != want) (
            if want == null then
              "${ts.permitCertUid} may fetch tailscaled's certificates, but no route on ${host} has its MagicDNS name ${model.fqdn}"
            else
              "Caddy serves ${model.fqdn} with tailscaled's certificate, but services.tailscale.permitCertUid is ${
                if ts.permitCertUid == null then "unset" else ts.permitCertUid
              }"
          )
        )
        ++ map (v: "tailscaled runs with ${v}, which fleet.json doesn't describe") (
          lib.filter (v: !(lib.elem v daemonVariables)) (
            map variable (lib.toList (tailscaled.serviceConfig.Environment or [ ]))
          )
          ++ lib.filter (lib.hasPrefix "TS_") (lib.attrNames (tailscaled.environment or { }))
        )
        ++
          lib.mapAttrsToList
            (
              name: _:
              "${name}.service runs a tailscale command that changes the node, which fleet.json doesn't describe"
            )
            (
              lib.filterAttrs (
                name: s: !(lib.elem name own) && lib.any runsCommand (unitTexts s)
              ) config.systemd.services
            )
        ++ lib.optionals (!model.acceptDns) (
          lib.mapAttrsToList
            (
              name: h:
              "${host} doesn't take the tailnet's DNS, and /etc/hosts doesn't give ${name} at ${h.networks.tailnet.address}"
            )
            (
              lib.filterAttrs (
                name: h:
                name != host
                && h ? tailscale
                && !(lib.elem name (config.networking.hosts.${h.networks.tailnet.address} or [ ]))
              ) config.fleetModel.resolved.hosts
            )
        )
      );
in
{
  assertions = map (message: {
    assertion = false;
    message = "fleet.json: ${message}";
  }) failures;
}
