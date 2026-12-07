# Realizes how a Mac joins the tailnet from its share of fleet.json. Someone signs a Mac in by hand, and
# its client keeps its settings in its own state, so the realizer runs nix-darwin's tailscaled unless the
# Mac runs Tailscale's app instead, and at the end of each activation has the client take the tailnet's
# DNS and routes as the model says, as NixOS's `tailscale set` does at every start (./tailscale-set.py).
# It then fails the activation, and a deploy goes back, when the client's name, tags or settings differ
# from the model or it sets what the model doesn't describe. Nothing changes until
# `fleetModel.tailscale.realize` turns it on.
#
# Either way, ../tailscale-check.nix refuses a Mac whose nix-darwin settings for Tailscale differ from the
# model while it evaluates.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  inherit (lib) mkOption types;
  cfg = config.fleetModel.tailscale;
  model = config.fleetModel.self.tailscale or null;
  expected = pkgs.writeText "fleet-tailscale-${config.fleetModel.host}.json" (
    builtins.toJSON {
      inherit (config.fleetModel) host;
      inherit (model)
        fqdn
        tags
        acceptDns
        acceptRoutes
        ;
    }
  );
  # Kept until ./tailscale-set.py has seen tailscaled write the Mac's DNS settings again, so an activation
  # that stops after removing nix-darwin's ts.net link leaves that to the next one.
  rewriteDns = "/var/db/fleet-tailscale-rewrite-dns";
  cli =
    if model.app then
      "${config.system.primaryUser} ${cfg.appCli}"
    else
      "root ${config.services.tailscale.package}/bin/tailscale";
in
{
  imports = [ ../tailscale-check.nix ];

  options.fleetModel.tailscale = {
    realize = mkOption {
      type = types.bool;
      default = false;
      description = "Make how the Mac joins the tailnet what fleet.json says, instead of only checking it.";
    };
    appCli = mkOption {
      type = types.str;
      default = "/Applications/Tailscale.app/Contents/MacOS/Tailscale";
      description = "The command line of Tailscale's app, on a Mac that runs the app.";
    };
  };

  config = lib.mkIf (cfg.realize && model != null) {
    services.tailscale.enable = !model.app;
    # tailscaled writes /etc/resolver itself, ts.net included. nix-darwin's ts.net is a symlink out of
    # /etc/resolver, which tailscaled 1.104 refuses to write through ("openat ts.net: path escapes from
    # parent") and then sets none of the Mac's DNS; and a ts.net tailscaled wrote first, which also
    # names its IPv6 resolver, stops nix-darwin's activation as a file of unknown content.
    environment.etc = lib.mkIf (!model.app) { "resolver/ts.net".enable = false; };
    # This activation's /etc step deletes that link, and tailscaled writes the Mac's DNS settings again
    # only when they change, so finding the link has ./tailscale-set.py change them.
    system.activationScripts.preActivation.text = lib.mkIf (!model.app) ''
      if [[ $(readlink /etc/resolver/ts.net 2>/dev/null) == /etc/static/resolver/ts.net ]]; then
        touch ${rewriteDns}
      fi
    '';
    system.activationScripts.postActivation.text = lib.mkOrder 2000 ''
      echo "applying fleet.json's Tailscale settings..." >&2
      ${lib.optionalString (!model.app) "FLEET_TAILSCALE_REWRITE_DNS=${rewriteDns} "}${pkgs.python3}/bin/python3 ${./tailscale-set.py} ${expected} ${cli}
    '';
  };
}
