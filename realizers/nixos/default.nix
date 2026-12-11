# Realizes a NixOS host's share of fleet.json: its memory budgets as slices, its VMs, its backup, its SSH, its
# Nix, its secrets, how it joins the tailnet, and the check that its deploy probes only units it has. A
# host that has the Projects SDK's host contract also imports ./routes.nix for its Caddy sites.
{
  imports = [
    ./slices.nix
    ./vms.nix
    ./backup.nix
    ./health.nix
    ./ssh.nix
    ./nix.nix
    ./secrets.nix
    ./tailscale.nix
  ];
}
