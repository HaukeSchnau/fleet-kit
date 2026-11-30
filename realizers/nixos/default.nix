# Realizes a NixOS host's share of fleet.json: its memory budgets as slices, and its backup.
{
  imports = [
    ./slices.nix
    ./backup.nix
  ];
}
