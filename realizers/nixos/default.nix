# Realizes a NixOS host's share of fleet.json: its memory budgets as slices, its backup, and the
# check that its deploy probes only units it has. A host that has the Projects SDK's host contract
# also imports ./routes.nix for its Caddy sites.
{
  imports = [
    ./slices.nix
    ./backup.nix
    ./health.nix
  ];
}
