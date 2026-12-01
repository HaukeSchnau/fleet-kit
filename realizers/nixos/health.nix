# Refuses a host whose deploy probes a unit the host doesn't have. The probes come from the host's
# `health` in fleet.json, and the deploy that reads them would wait for such a unit after every switch
# until its time ran out, then go back to the system the host ran.
{ config, lib, ... }:
let
  inherit (config.fleetModel) host;
  missing = lib.filter (
    p: !(config.systemd.units.${p.unit}.enable or false)
  ) config.fleetModel.self.health.units;
in
{
  assertions = map (p: {
    assertion = false;
    message = "fleet.json: ${p.instance or "host:${host}"} probes ${p.unit}, which ${host} doesn't have";
  }) missing;
}
