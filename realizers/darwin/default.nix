# Realizes a Mac's share of fleet.json: its SSH, its Nix, its secrets and how it joins the tailnet. Each
# part only checks the Mac against the model until its `fleetModel.<part>.realize` turns it on.
{
  imports = [
    ./ssh.nix
    ./nix.nix
    ./secrets.nix
    ./tailscale.nix
  ];
}
