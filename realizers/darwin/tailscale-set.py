"""Applies a Mac's Tailscale settings from the fleet model and fails where the client's state differs.

It runs as root at the end of the Mac's activation, as `tailscale set` runs at every start of tailscaled on
NixOS: whether the client takes the tailnet's DNS and routes. Its name, tags and login stay what the
person who signed it in and the tailnet's policy gave it, so it only checks those, along with what the
model doesn't describe: advertised routes, tags or services, an exit node, Tailscale SSH, another control
server, shields up. It checks those before it changes anything, and changes only a setting that differs.
As on NixOS, what it sets stays when the Mac goes back to an earlier system.

Usage: tailscale-set.py <expected.json> <user> <tailscale> [args...]
`user` runs the client's CLI (Tailscale's app answers only its own user), or "root" for nix-darwin's
tailscaled; the CLI is `tailscale` and its args.
expected.json: {host, fqdn, tags, acceptDns, acceptRoutes}.
"""

import json
import subprocess
import sys

# Tailscale's own control server, by every name the client gives it.
CONTROL = {"", "https://controlplane.tailscale.com", "https://login.tailscale.com"}
# What `tailscale set` applies: its flag and the prefs field that holds it, by the model's name.
SETTINGS = {"acceptDns": ("--accept-dns", "CorpDNS"), "acceptRoutes": ("--accept-routes", "RouteAll")}


def unset(expected, prefs):
    """The flags `tailscale set` needs for the settings that differ from the model."""
    return [f"{flag}={str(expected[name]).lower()}" for name, (flag, field) in SETTINGS.items() if prefs.get(field) != expected[name]]


def problems(expected, prefs, status):
    """The differences `tailscale set` can't fix between the client's state and the model, as messages."""
    found = []
    self = status.get("Self") or {}

    def differ(what, have, want):
        if have != want:
            found.append(f"{what} is {json.dumps(have)}; fleet.json gives {json.dumps(want)}")

    differ("its MagicDNS name", (self.get("DNSName") or "").rstrip("."), expected["fqdn"])
    differ("its tags", sorted(self.get("Tags") or []), sorted(expected["tags"]))
    if (prefs.get("ControlURL") or "") not in CONTROL:
        found.append(f"its control server is {prefs['ControlURL']}, which fleet.json doesn't describe")
    if prefs.get("ShieldsUp"):
        found.append("it has shields up, so the tailnet can't reach it")
    for name in ("AdvertiseRoutes", "AdvertiseTags", "AdvertiseServices"):
        if prefs.get(name):
            found.append(f"it sets {name} {json.dumps(prefs[name])}, which fleet.json doesn't describe")
    if prefs.get("ExitNodeID") or prefs.get("ExitNodeIP"):
        found.append("it uses an exit node, which fleet.json doesn't describe")
    if prefs.get("RunSSH"):
        found.append("it runs Tailscale SSH, which fleet.json doesn't describe")
    if (prefs.get("AppConnector") or {}).get("Advertise"):
        found.append("it advertises an app connector, which fleet.json doesn't describe")
    return found


def main():
    expected_path, user, *cli = sys.argv[1:]
    with open(expected_path) as f:
        expected = json.load(f)
    # Under sudo with a login's environment, the app's CLI (1.104) said its GUI failed to start; with only
    # these two variables it answers.
    prefix = [] if user == "root" else ["/usr/bin/sudo", "-n", "-u", user, "-H"]
    env = {"PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "LANG": "C"}

    def run(*args):
        r = subprocess.run(prefix + cli + list(args), capture_output=True, text=True, env=env, timeout=60)
        if r.returncode != 0:
            sys.exit(f"fleet.json: {expected['host']}'s Tailscale: {' '.join(args)} fails: {r.stderr.strip()}")
        return r.stdout

    prefs = json.loads(run("debug", "prefs"))
    found = problems(expected, prefs, json.loads(run("status", "--json")))
    flags = unset(expected, prefs)
    if found:
        found += [f"it needs `tailscale set {flag}`" for flag in flags]
    elif flags:
        print(f"tailscale set {' '.join(flags)}", file=sys.stderr)
        run("set", *flags)
        prefs = json.loads(run("debug", "prefs"))
        found = problems(expected, prefs, json.loads(run("status", "--json")))
        found += [f"`tailscale set {flag}` didn't take" for flag in unset(expected, prefs)]
    for p in found:
        print(f"fleet.json: {expected['host']}'s Tailscale: {p}", file=sys.stderr)
    sys.exit(1 if found else 0)


if __name__ == "__main__":
    main()
