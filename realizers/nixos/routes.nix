# Realizes a host's routes as Caddy sites, and refuses a host whose Caddy serves other sites than its share
# of fleet.json declares. A plain route is a port and a visibility: its site passes every request to the
# port on loopback, from the Tailnet only unless it is public, and from the host itself only when it is
# local. The realizer also writes a redirect's site, the site of a static route with a root, and the sites of
# the host's wildcard `*.<domain>` and its wildcard routes, which answer 404 for the names nothing serves
# below them. Every other site comes from a module of its own: routes behind the sign-in proxy (`signIn`),
# static routes without a root and routes that need more (`custom`), and the ports Caddy holds for an
# endpoint (`caddy`). Routes made at runtime are out of a switch's reach, so neither the realizer nor its
# check sees them.
#
# Sites go into `fleet.services.caddy.virtualHosts` and `rawSites`, the host contract of the Projects SDK,
# where its app deployments put theirs and from which the host's other modules read every name it serves.
# The check reads Caddy's virtual hosts and `fleet.services.caddy.rawSites`; a site written straight into
# `services.caddy.extraConfig` is text it can't read.
{ config, lib, ... }:
let
  inherit (config.fleetModel) host resolved self;
  cfg = config.fleetModel.routes;
  caddy = config.fleet.services.caddy;
  made = lib.filter (r: !r.runtime) self.routes;
  wildcard = r: lib.hasPrefix "*." r.fqdn;
  # A static route has no port.
  plain = lib.filter (r: r ? port && !(r ? custom) && !(r ? signIn)) made;
  files = lib.filter (r: r ? root && !(r ? custom)) made;
  redirects = lib.filter (r: r ? redirect) made;
  wildcards =
    lib.filter (r: wildcard r && !(r ? custom)) made
    ++ lib.optional (self ? domain) {
      fqdn = "*.${self.domain}";
      domain = true;
    };
  # The site a route's visibility gives: open to everyone when public, to the host itself when local.
  restricted =
    r:
    {
      tailscaleOnly = r.visibility != "public";
    }
    // lib.optionalAttrs (r.visibility == "local") {
      sourceRanges = [
        "127.0.0.1/32"
        "::1/128"
      ];
    };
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
  options.fleetModel.routes.tls = {
    wildcards = lib.mkOption {
      type = lib.types.lines;
      default = "";
      description = "The `tls` block of the sites of the host's wildcard routes; empty leaves their certificates to Caddy's global settings.";
    };
    domain = lib.mkOption {
      type = lib.types.lines;
      default = "";
      description = "The `tls` block of the site of the host's wildcard `*.<domain>`; empty leaves its certificate to Caddy's global settings.";
    };
  };

  config = {
    fleet.services.caddy.virtualHosts = lib.listToAttrs (
      map (
        r:
        lib.nameValuePair r.fqdn (
          {
            backend.port = r.port;
          }
          // restricted r
        )
      ) plain
      ++ map (
        r:
        lib.nameValuePair r.fqdn (
          {
            extraConfig = ''
              root * ${r.root}

              header {
                Referrer-Policy "no-referrer"
                X-Content-Type-Options "nosniff"
              }

              encode zstd gzip
              file_server${lib.optionalString (r.browse or false) " browse"}
            '';
          }
          // restricted r
        )
      ) files
      ++ map (
        r:
        lib.nameValuePair r.fqdn (
          {
            extraConfig = ''
              redir ${r.redirect}{uri} 308
            '';
          }
          // restricted r
        )
      ) (lib.filter (r: r.visibility != "public") redirects)
    );

    # A public redirect needs no source check, so it is a site of its own.
    fleet.services.caddy.rawSites = lib.listToAttrs (
      map (
        r:
        lib.nameValuePair r.fqdn {
          extraConfig = ''
            redir ${r.redirect}{uri} 308
          '';
        }
      ) (lib.filter (r: r.visibility == "public") redirects)
      ++ map (
        r:
        let
          tls = if r.domain or false then cfg.tls.domain else cfg.tls.wildcards;
        in
        # A name can't hold "/", so no redirect's site takes a wildcard's key.
        lib.nameValuePair "wildcard-${lib.removePrefix "*." r.fqdn}/" {
          siteLabel = r.fqdn;
          extraConfig = if tls == "" then "respond 404" else "${tls}\n\nrespond 404\n";
        }
      ) wildcards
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
  };
}
