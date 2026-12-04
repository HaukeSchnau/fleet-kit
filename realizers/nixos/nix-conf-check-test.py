"""nix-conf-check.py against nix.conf files Nix reads, with nix on PATH. Exits 1 on a failure."""

import base64
import importlib.util
import os
import shutil
import sys
import tempfile

HERE = os.path.dirname(os.path.abspath(__file__))
spec = importlib.util.spec_from_file_location("nix_conf_check", os.path.join(HERE, "nix-conf-check.py"))
check = importlib.util.module_from_spec(spec)
spec.loader.exec_module(check)

NIX = shutil.which("nix")
PIN = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIPCb3Pb+vC/50guNIgSm+FpnxqFF9uMOzFKoD2D/K3Ov"
b64 = lambda s: base64.b64encode(f"{s}\n".encode()).decode()  # noqa: E731

# What NixOS writes for a host that substitutes from two caches, sends x86_64 builds to desk and signs
# what it publishes.
CONF = """experimental-features = nix-command
substituters = https://cache.example.org https://cache.desk.example.net
trusted-public-keys = cache.example.org-1:bWFkZS11cCBrZXkgb2YgdGhlIHVwc3RyZWFtIG9uZSE= cache.desk.example.net-1:bWFkZS11cCBrZXkgb2YgdGhlIGJ1aWxkIGNhY2hlISE=
trusted-users = root alex
max-jobs = 2
cores = 0
sandbox = true
system-features = nixos-test benchmark big-parallel kvm
secret-key-files = /run/secrets/edge-signing-key
"""
MACHINES = f"ssh-ng://alex@100.64.0.3 x86_64-linux /home/alex/.ssh/id_ed25519 4 1 big-parallel - {b64(PIN)}\n"
EXPECTED = {
    "host": "edge",
    "substituters": ["https://cache.example.org", "https://cache.desk.example.net"],
    "keys": [
        "cache.example.org-1:bWFkZS11cCBrZXkgb2YgdGhlIHVwc3RyZWFtIG9uZSE=",
        "cache.desk.example.net-1:bWFkZS11cCBrZXkgb2YgdGhlIGJ1aWxkIGNhY2hlISE=",
    ],
    "trustedUsers": ["root", "alex"],
    "maxJobs": 2,
    "cores": 0,
    "sandbox": True,
    "minFree": None,
    "maxFree": None,
    "features": ["nixos-test", "benchmark", "big-parallel", "kvm"],
    "signing": ["/run/secrets/edge-signing-key"],
    "hook": "",
    "builders": [
        {
            "address": "100.64.0.3", "port": 22, "user": "alex", "systems": ["x86_64-linux"], "maxJobs": 4,
            "speedFactor": 1, "features": ["big-parallel"], "keyFile": "/home/alex/.ssh/id_ed25519",
            "publicHostKey": b64(PIN),
        }
    ],
}

# name, lines appended to nix.conf, the machines file (None: MACHINES), changes to EXPECTED, what fails
CASES = [
    ("as the model says", "", None, {}, None),
    ("a raw line after the settings", "max-jobs = 12\n", None, {}, "max-jobs is 12"),
    ("a setting under its old name", "build-max-jobs = 9\n", None, {}, "max-jobs is 9"),
    ("an extra substituter", "extra-substituters = https://rogue.example.org\n", None, {}, "substituters is"),
    ("an extra key", "extra-trusted-public-keys = rogue-1:AAAA\n", None, {}, "trusted-public-keys is"),
    ("a trusted-only substituter", "trusted-substituters = https://rogue.example.org\n", None, {}, "trusted-substituters"),
    ("another trusted user", "extra-trusted-users = nobody\n", None, {}, "trusted-users is"),
    ("a free-space floor", "min-free = 1\n", None, {}, "min-free is 1"),
    ("a second signing key", "secret-key-files = /run/secrets/edge-signing-key /run/rogue\n", None, {}, "secret-key-files is"),
    ("a hook after each build", "post-build-hook = /run/upload\n", None, {}, "post-build-hook"),
    ("the hook that queues every build", "post-build-hook = /run/queue\n", None, {"hook": "/run/queue"}, None),
    ("another hook than the one that queues", "post-build-hook = /run/upload\n", None, {"hook": "/run/queue"}, "post-build-hook"),
    ("no hook where one queues every build", "", None, {"hook": "/run/queue"}, "post-build-hook"),
    ("builders set by hand", "builders =\n", None, {}, "the build machines is []"),
    ("another file included", "!include /etc/nix/extra.conf\n", None, {}, "includes another file"),
    ("a pin with its comment", "", MACHINES.replace(b64(PIN), b64(f"{PIN} root@desk")), {}, None),
    ("a machine for fewer systems", "", None,
     {"builders": [{**EXPECTED["builders"][0], "systems": ["x86_64-linux", "i686-linux"]}]}, "the build machines"),
    ("a machine through another program", "", MACHINES.replace("@100.64.0.3", "@100.64.0.3?remote-program=/bin/admit"), {}, "the build machines"),
    ("a machine with another key file", "", None,
     {"builders": [{**EXPECTED["builders"][0], "keyFile": "/etc/nix/builder-key"}]}, "the build machines"),
    ("a key file the host doesn't name", "", None, {"builders": [{**EXPECTED["builders"][0], "keyFile": None}]}, None),
    ("no builders, as NixOS writes it", "builders =\n", "-", {"builders": []}, None),
    ("one build per core", "max-jobs = auto\n", None, {"maxJobs": "auto"}, None),
    ("a fixed number as many as the CPUs", f"max-jobs = {os.cpu_count()}\n", None, {"maxJobs": "auto"}, "max-jobs is \"%d\"" % os.cpu_count()),
    ("a second machine after a semicolon", "", MACHINES.rstrip("\n") + " ; ssh-ng://root@rogue.example.org x86_64-linux\n", {}, "the build machines"),
    ("a comment after the machine", "", MACHINES.rstrip("\n") + " # desk, at home\n# all\n", {}, None),
    ("another machines file", "", MACHINES + "@/etc/nix/more-machines\n", {}, "reads another one"),
    ("no nix.conf", None, None, {}, "installs no /etc/nix/nix.conf"),
    ("a comment with a semicolon", "", MACHINES + "# old; ssh-ng://root@rogue.example.org x86_64-linux\n", {}, None),
    ("auto with a comment", "max-jobs = auto # one per core\n", None, {"maxJobs": "auto"}, None),
    ("auto for a fixed number as many as the CPUs", "max-jobs = auto\n", None, {"maxJobs": os.cpu_count()}, "max-jobs is \"auto\""),
]

failed = 0
for name, extra, machines, changes, fails in CASES:
    with tempfile.TemporaryDirectory() as etc:
        os.mkdir(os.path.join(etc, "nix"))
        if extra is not None:
            with open(os.path.join(etc, "nix", "nix.conf"), "w") as f:
                f.write(CONF + extra)
        if machines != "-":
            with open(os.path.join(etc, "nix", "machines"), "w") as f:
                f.write(MACHINES if machines is None else machines)
        problems = check.check(NIX, etc, {**EXPECTED, **changes})
        if fails is None and problems:
            print(f"{name}: refused: {problems}")
            failed += 1
        elif fails is not None and not any(fails in p for p in problems):
            print(f"{name}: passed or reads {problems}, expected \"{fails}\"")
            failed += 1
if failed:
    sys.exit(1)
print(f"{len(CASES)} nix.conf cases pass")
