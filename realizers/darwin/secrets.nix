# Compares the sops keys a Mac reads with its share of fleet.json, without changing where it reads them
# from (../secrets-check.nix).
{
  imports = [ ../secrets-check.nix ];
}
