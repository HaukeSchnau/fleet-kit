# Realizes how a NixOS host joins the tailnet from its share of fleet.json: the tags it asks for when it
# joins with a key, or the Headscale it joins instead of Tailscale, which takes the tags from the key
# alone; its MagicDNS name, and whether it takes the tailnet's DNS and routes, which
# `tailscale set` applies again at every start; its Caddy's access to tailscaled's certificate for the
# host's MagicDNS name, when a route has that name; and on a host that doesn't take the tailnet's DNS,
# the other hosts' names at their Tailscale addresses in /etc/hosts. The key it joins with, and where it
# lies, stay the host's own. Nothing changes until `fleetModel.tailscale.realize` turns it on.
#
# Either way, ../tailscale-check.nix refuses a host whose Tailscale differs from the model while it
# evaluates.
{ config, lib, ... }:
let
  inherit (lib) mkOption types;
  cfg = config.fleetModel.tailscale;
  model = config.fleetModel.self.tailscale or null;
  control = config.fleetModel.resolved.tailnet.controlUrl or null;
  settings = [
    "--hostname=${model.name}"
    "--accept-dns=${lib.boolToString model.acceptDns}"
    "--accept-routes=${lib.boolToString model.acceptRoutes}"
  ];
  others = lib.filterAttrs (
    name: h: name != config.fleetModel.host && h ? tailscale
  ) config.fleetModel.resolved.hosts;
in
{
  imports = [ ../tailscale-check.nix ];

  options.fleetModel.tailscale.realize = mkOption {
    type = types.bool;
    default = false;
    description = "Make how the host joins the tailnet what fleet.json says, instead of only checking it.";
  };

  config = lib.mkIf (cfg.realize && model != null) {
    services.tailscale = {
      enable = true;
      # Tags and the coordination server apply only when the host logs in; `tailscale set` takes the
      # rest again at every start.
      extraUpFlags =
        lib.optional (
          model.tags != [ ] && control == null
        ) "--advertise-tags=${lib.concatStringsSep "," model.tags}"
        ++ lib.optional (control != null) "--login-server=${control}"
        ++ settings;
      extraSetFlags = settings;
      permitCertUid = lib.mkIf model.certificate config.services.caddy.user;
    };
    # Without the tailnet's DNS, MagicDNS doesn't answer the names its clients dial the others by.
    networking.hosts = lib.mkIf (!model.acceptDns) (
      lib.mapAttrs' (name: h: lib.nameValuePair h.networks.tailnet.address [ name ]) others
    );
  };
}
