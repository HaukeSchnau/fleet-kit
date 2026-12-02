"""tailscale-set.py's comparison of a client's prefs and status with the model. Exits 1 on a failure."""

import importlib.util
import json
import os
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
spec = importlib.util.spec_from_file_location("tailscale_set", os.path.join(HERE, "tailscale-set.py"))
check = importlib.util.module_from_spec(spec)
spec.loader.exec_module(check)

EXPECTED = {"host": "laptop", "fqdn": "laptop.example-tailnet.ts.net", "tags": ["tag:server"], "acceptDns": True, "acceptRoutes": True}
# As Tailscale's app on a Mac reports them, trimmed to what the check reads and a little more.
PREFS = {
    "ControlURL": "https://controlplane.tailscale.com",
    "RouteAll": True,
    "CorpDNS": True,
    "ExitNodeID": "",
    "ExitNodeIP": "",
    "AdvertiseRoutes": None,
    "AdvertiseTags": None,
    "AdvertiseServices": None,
    "RunSSH": False,
    "AppConnector": {"Advertise": False},
    "WantRunning": True,
}
STATUS = {"Self": {"DNSName": "laptop.example-tailnet.ts.net.", "Tags": ["tag:server"]}}

CASES = [
    ("as declared", PREFS, STATUS, 0),
    ("routes off, which `tailscale set` fixes", {**PREFS, "RouteAll": False}, STATUS, 0),
    ("another name", PREFS, {"Self": {**STATUS["Self"], "DNSName": "laptop-1.example-tailnet.ts.net."}}, 1),
    ("untagged", PREFS, {"Self": {"DNSName": STATUS["Self"]["DNSName"]}}, 1),
    ("an exit node", {**PREFS, "ExitNodeID": "nABC"}, STATUS, 1),
    ("an advertised route", {**PREFS, "AdvertiseRoutes": ["10.0.0.0/8"]}, STATUS, 1),
    ("Tailscale SSH", {**PREFS, "RunSSH": True}, STATUS, 1),
    ("another control server", {**PREFS, "ControlURL": "https://headscale.example.net"}, STATUS, 1),
    ("an app connector", {**PREFS, "AppConnector": {"Advertise": True}}, STATUS, 1),
    ("shields up", {**PREFS, "ShieldsUp": True}, STATUS, 1),
    ("the default control server's empty name", {**PREFS, "ControlURL": ""}, STATUS, 0),
    ("the default control server's old name", {**PREFS, "ControlURL": "https://login.tailscale.com"}, STATUS, 0),
]
# (name, prefs, the flags `tailscale set` gets)
SET_CASES = [
    ("as declared", PREFS, []),
    ("routes off", {**PREFS, "RouteAll": False}, ["--accept-routes=true"]),
    ("both off", {**PREFS, "RouteAll": False, "CorpDNS": False}, ["--accept-dns=true", "--accept-routes=true"]),
]


def main():
    failed = 0
    for name, prefs, status, count in CASES:
        found = check.problems(EXPECTED, prefs, status)
        if len(found) != count:
            print(f"{name}: {len(found)} problems, expected {count}: {json.dumps(found)}", file=sys.stderr)
            failed += 1
    for name, prefs, flags in SET_CASES:
        if check.unset(EXPECTED, prefs) != flags:
            print(f"{name}: sets {check.unset(EXPECTED, prefs)}, expected {flags}", file=sys.stderr)
            failed += 1
    if failed:
        sys.exit(1)
    print(f"{len(CASES) + len(SET_CASES)} Tailscale cases pass")


if __name__ == "__main__":
    main()
