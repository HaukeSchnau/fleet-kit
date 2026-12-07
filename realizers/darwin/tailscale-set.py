"""Applies a Mac's Tailscale settings from the fleet model and fails where the client's state differs.

It runs as root at the end of the Mac's activation, as `tailscale set` runs at every start of tailscaled on
NixOS: whether the client takes the tailnet's DNS and routes. Its name, tags and login stay what the
person who signed it in and the tailnet's policy gave it, so it only checks those, along with what the
model doesn't describe: advertised routes, tags or services, an exit node, Tailscale SSH, another control
server, shields up. It checks those before it changes anything, and changes only a setting that differs.
As on NixOS, what it sets stays when the Mac goes back to an earlier system.

When FLEET_TAILSCALE_REWRITE_DNS names a file that exists, which the activation creates when it finds a
link in /etc/resolver that kept tailscaled from writing there, it has tailscaled write the Mac's DNS
settings again, without a restart. It deletes the file once the client reports no DNS failure and, with
MagicDNS on, the Mac's resolver gives this node's MagicDNS name one of its Tailscale addresses; otherwise it
fails, so the next activation tries again.

Usage: tailscale-set.py <expected.json> <user> <tailscale> [args...]
`user` runs the client's CLI (Tailscale's app answers only its own user), or "root" for nix-darwin's
tailscaled; the CLI is `tailscale` and its args.
expected.json: {host, fqdn, tags, acceptDns, acceptRoutes}.
"""

import ipaddress
import json
import os
import subprocess
import sys
import time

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


def dns_failures(status):
    """The client's health warnings that it couldn't set the Mac's DNS."""
    return [w for w in status.get("Health") or [] if "DNS" in w]


def resolve(name, timeout):
    """The addresses the Mac's resolver gives a name, as apps get them, or none within the timeout."""
    if timeout <= 0:
        return []
    try:
        out = subprocess.run(["/usr/bin/dscacheutil", "-q", "host", "-a", "name", name], capture_output=True, text=True, timeout=timeout).stdout
    except subprocess.TimeoutExpired:
        return []
    return [line.split(":", 1)[1].strip() for line in out.splitlines() if line.startswith(("ip_address:", "ipv6_address:"))]


def addresses(texts):
    """IP addresses, compared by value, so that `::` and leading zeros don't matter."""
    found = set()
    for text in texts:
        try:
            found.add(ipaddress.ip_address(text))
        except ValueError:
            pass
    return found


def unresolved(status, lookup):
    """Why the Mac doesn't resolve this node's MagicDNS name, from `tailscale status --json`, to its addresses.

    tailscaled reports CurrentTailnet only once it has a network map, so only an explicit MagicDNSEnabled
    false skips the lookup.
    """
    tailnet = status.get("CurrentTailnet")
    if not isinstance(tailnet, dict):
        return ["tailscaled has no network map yet"]
    if tailnet.get("MagicDNSEnabled") is False:
        return []
    self = status.get("Self")
    self = self if isinstance(self, dict) else {}
    name = (self.get("DNSName") or "").rstrip(".")
    if not name:
        return ["tailscaled gives this node no MagicDNS name"]
    got = lookup(name)
    if addresses(got) & addresses(self.get("TailscaleIPs") or []):
        return []
    return [f"the Mac's resolver gives its MagicDNS name {name} {', '.join(got) or 'no address'}"]


def verify_dns(read_status, lookup, budget, clock=time.monotonic, sleep=time.sleep):
    """What still keeps the Mac from resolving through tailscaled after up to budget seconds, or nothing.

    macOS applies a resolver change in the background, so it asks again until the budget runs out, and
    gives every command and sleep only the time left. read_status(timeout) returns `tailscale status
    --json` or None; lookup(name, timeout) returns the name's addresses.
    """
    deadline = clock() + budget
    left = ["tailscaled didn't answer in time"]
    # Each command and sleep reads the time left once, so it never gets a negative timeout.
    while (remaining := deadline - clock()) > 0:
        status = read_status(remaining)
        if not isinstance(status, dict):
            left = ["`tailscale status` gave no usable answer in time"]
        else:
            left = dns_failures(status) or unresolved(status, lambda name: lookup(name, min(5, max(0, deadline - clock()))))
        if not left:
            return []
        remaining = deadline - clock()
        if remaining > 0:
            sleep(min(0.5, remaining))
    return left


def rewrite_dns(marker, set_dns, read_status, lookup, budget=20, clock=time.monotonic, sleep=time.sleep):
    """Has tailscaled write the Mac's DNS settings again and deletes the marker once that works.

    tailscaled writes them only when they change, so switching them off and on makes it write what the
    removed link kept it from writing. Returns what didn't work, and then keeps the marker.
    """
    set_dns(False)
    set_dns(True)
    left = verify_dns(read_status, lookup, budget, clock, sleep)
    if not left:
        os.remove(marker)
    return left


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
    def read_status(timeout):
        try:
            r = subprocess.run(prefix + cli + ["status", "--json"], capture_output=True, text=True, env=env, timeout=timeout)
            return json.loads(r.stdout) if r.returncode == 0 else None
        except (subprocess.TimeoutExpired, ValueError):
            return None

    rewrite = os.environ.get("FLEET_TAILSCALE_REWRITE_DNS")
    if not found and rewrite and os.path.exists(rewrite):
        if not expected["acceptDns"]:
            os.remove(rewrite)
        else:
            print("tailscale set --accept-dns=false, then true, so tailscaled writes the Mac's DNS again", file=sys.stderr)
            left = rewrite_dns(rewrite, lambda on: run("set", f"--accept-dns={str(on).lower()}"), read_status, resolve)
            found += [f"after writing its DNS settings again, {p}" for p in left]
    for p in found:
        print(f"fleet.json: {expected['host']}'s Tailscale: {p}", file=sys.stderr)
    sys.exit(1 if found else 0)


if __name__ == "__main__":
    main()
