"""tailscale-set.py's comparison of a client's prefs and status with the model. Exits 1 on a failure."""

import importlib.util
import json
import os
import sys
import tempfile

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
# As `tailscale status --json` reports a node with MagicDNS on, trimmed.
SELF = {
    "CurrentTailnet": {"MagicDNSEnabled": True, "MagicDNSSuffix": "example-tailnet.ts.net"},
    "Self": {"DNSName": "laptop.example-tailnet.ts.net.", "TailscaleIPs": ["100.64.0.3", "fd7a:115c:a1e0::3"]},
}
# The two warnings tailscaled 1.104 reported when a link in /etc/resolver stopped it.
DNS_FAILURE = [
    "Tailscale failed to set the DNS configuration of your device: openat ts.net: path escapes from parent",
    "openat ts.net: path escapes from parent",
]


def answers(*addresses):
    """A resolver that gives the node's name these addresses and fails the test for any other name."""

    def lookup(name):
        assert name == "laptop.example-tailnet.ts.net", name
        return list(addresses)

    return lookup


def unasked(name):
    raise AssertionError(f"looked up {name} with MagicDNS off")


def resolver_cases():
    """(name, got, expected) for the health warnings and the node's own MagicDNS name."""
    return [
        ("its IPv4 address", check.unresolved(SELF, answers("100.64.0.3")), []),
        ("its IPv6 address, written out", check.unresolved(SELF, answers("fd7a:115c:a1e0:0:0:0:0:3")), []),
        ("another address", len(check.unresolved(SELF, answers("192.0.2.7"))), 1),
        ("no address", len(check.unresolved(SELF, answers())), 1),
        ("something that isn't an address", len(check.unresolved(SELF, answers("nonsense"))), 1),
        ("MagicDNS off", check.unresolved({**SELF, "CurrentTailnet": {"MagicDNSEnabled": False}}, unasked), []),
        ("no network map yet", len(check.unresolved({**SELF, "CurrentTailnet": None}, unasked)), 1),
        ("MagicDNS on without a name", len(check.unresolved({**SELF, "Self": {"DNSName": ""}}, unasked)), 1),
        ("no DNS failure", check.dns_failures({"Health": []}), []),
        ("the failure a link caused", len(check.dns_failures({"Health": DNS_FAILURE})), 1),
        ("another warning", check.dns_failures({"Health": ["Tailscale can't reach the coordination server"]}), []),
    ]


class Clock:
    """A clock that only the commands' and sleeps' time moves."""

    def __init__(self):
        self.now = 0.0

    def __call__(self):
        return self.now

    def sleep(self, seconds):
        assert seconds >= 0, seconds
        self.now += seconds


def budget_cases():
    """(name, got, expected) for the rewrite's 20 s budget, on a clock that slow commands move."""
    cases = []
    healthy = {**SELF, "Health": []}

    # `tailscale status` that would take 30 s gets only the time left, and times out.
    clock = Clock()

    def slow_status(timeout):
        clock.sleep(min(timeout, 30))
        return None if timeout < 30 else healthy

    left = check.verify_dns(slow_status, answers("100.64.0.3"), 20, clock, clock.sleep)
    cases += [("a slow status, its time", clock.now <= 20, True), ("a slow status, its result", len(left), 1)]

    # Lookups that each run out their time.
    clock = Clock()

    def silent(name, timeout):
        clock.sleep(timeout)
        return []

    left = check.verify_dns(lambda timeout: healthy, silent, 20, clock, clock.sleep)
    cases += [("lookups that time out, their time", clock.now <= 20, True), ("lookups that time out, their result", len(left), 1)]

    # A clock that moves on every read: the deadline can pass between deciding to sleep and sleeping.
    # 0.046 s per read lands a check inside the last 0.046 s before the deadline.
    class Ticking(Clock):
        def __call__(self):
            self.now += 0.046
            return self.now

    clock = Ticking()
    left = check.verify_dns(lambda timeout: {**healthy, "Health": ["DNS is broken"]}, unasked, 20, clock, clock.sleep)
    cases += [("a clock that moves on every read, its result", len(left), 1)]

    # `tailscale status` that answers with JSON of the wrong shape counts as no answer.
    clock = Clock()
    left = check.verify_dns(lambda timeout: [], unasked, 20, clock, clock.sleep)
    cases += [("a status of the wrong shape, its result", left, ["`tailscale status` gave no usable answer in time"])]

    with tempfile.TemporaryDirectory() as d:
        marker = os.path.join(d, "rewrite-dns")
        calls = []

        # tailscaled answers, without a network map yet, until the budget runs out.
        open(marker, "w").close()
        clock = Clock()
        left = check.rewrite_dns(marker, calls.append, lambda timeout: {"Health": [], "CurrentTailnet": None}, unasked, 20, clock, clock.sleep)
        cases += [
            ("no network map, the marker", os.path.exists(marker), True),
            ("no network map, its result", left, ["tailscaled has no network map yet"]),
            ("no network map, its time", clock.now <= 20, True),
            ("DNS switched off, then on", list(calls), [False, True]),
        ]

        # The Mac resolves its name once tailscaled has its network map.
        clock = Clock()
        states = iter([{"Health": [], "CurrentTailnet": None}, healthy])
        left = check.rewrite_dns(marker, calls.append, lambda timeout: next(states), lambda name, timeout: ["100.64.0.3"], 20, clock, clock.sleep)
        cases += [("resolved, the marker", os.path.exists(marker), False), ("resolved, its result", left, [])]
    return cases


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
    dns_cases = resolver_cases() + budget_cases()
    for name, got, want in dns_cases:
        if got != want:
            print(f"{name}: {json.dumps(got)}, expected {json.dumps(want)}", file=sys.stderr)
            failed += 1
    if failed:
        sys.exit(1)
    print(f"{len(CASES) + len(SET_CASES) + len(dns_cases)} Tailscale cases pass")


if __name__ == "__main__":
    main()
