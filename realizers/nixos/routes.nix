# Realizes a host's plain routes as Caddy sites, and refuses a host whose Caddy serves other sites
# than its share of fleet.json declares. A plain route is a port and a visibility: its site passes
# every request to the port on loopback, from the Tailnet only unless it is public, and from the
# host itself only when it is local. Every other site comes from a module of its own: routes that
# serve files or need more than a proxy (`custom`), the host's wildcard `*.<domain>`, and the ports
# Caddy holds for an endpoint (`caddy`). Routes made at runtime are out of a switch's reach, so
# neither the realizer nor its check sees them.
#
# Sites go into `fleet.services.caddy.virtualHosts`, the host contract of the Projects SDK, where
# its app deployments put theirs and from which the host's other modules read every name it serves.
# The check reads Caddy's virtual hosts and `fleet.services.caddy.rawSites`; a site written straight
# into `services.caddy.extraConfig` is text it can't read.
{ config, lib, ... }:
let
  inherit (config.fleetModel) host resolved self;
  caddy = config.fleet.services.caddy;
  made = lib.filter (r: !r.runtime) self.routes;
  # A static route has no port.
  plain = lib.filter (r: r ? port && !(r ? custom)) made;
  held = lib.concatMap (
    id: map (e: e // { instance = id; }) (lib.filter (e: e ? caddy) resolved.instances.${id}.endpoints)
  ) self.instances;
  declared =
    map (r: {
      site = r.fqdn;
      by = r.instance;
    }) made
    ++ lib.optional (self ? domain) {
      site = "*.${self.domain}";
      by = "host:${host}";
    }
    ++ map (e: {
      site = "http://${lib.optionalString (e.visibility == "local") "127.0.0.1"}:${toString e.port}";
      by = e.instance;
    }) held;
  served =
    lib.concatMap (v: [ v.hostName ] ++ v.serverAliases) (
      lib.attrValues config.services.caddy.virtualHosts
    )
    ++ map (s: s.siteLabel) (lib.attrValues caddy.rawSites);
  sites = map (d: d.site) declared;
in
{
  fleet.services.caddy.virtualHosts = lib.listToAttrs (
    map (
      r:
      lib.nameValuePair r.fqdn (
        {
          backend.port = r.port;
          tailscaleOnly = r.visibility != "public";
        }
        // lib.optionalAttrs (r.visibility == "local") {
          sourceRanges = [
            "127.0.0.1/32"
            "::1/128"
          ];
        }
      )
    ) plain
  );

  assertions =
    lib.optional (declared != [ ] && !config.services.caddy.enable) {
      assertion = false;
      message = "fleet.json: ${host} declares ${toString sites}, but its Caddy is off";
    }
    ++ map (site: {
      assertion = false;
      message = "fleet.json: ${host}'s Caddy serves ${site}, which nothing on ${host} declares";
    }) (lib.subtractLists sites served)
    ++ map (d: {
      assertion = false;
      message = "fleet.json: ${d.by} declares ${d.site}, which ${host}'s Caddy doesn't serve";
    }) (lib.filter (d: !lib.elem d.site served) declared);
}
