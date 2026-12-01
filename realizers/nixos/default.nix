# Realizes a NixOS host's share of fleet.json: its memory budgets as slices, its backup, and the
# check that its deploy probes only units it has.
{
  imports = [
    ./slices.nix
    ./backup.nix
    ./health.nix
  ];
}
