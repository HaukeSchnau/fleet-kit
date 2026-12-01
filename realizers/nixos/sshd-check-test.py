"""sshd-check.py against configurations sshd reads, with the sshd on PATH. Exits 1 on a failure."""

import json
import os
import shutil
import subprocess
import sys
import tempfile

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import importlib.util  # noqa: E402

spec = importlib.util.spec_from_file_location("sshd_check", os.path.join(HERE, "sshd-check.py"))
check = importlib.util.module_from_spec(spec)
spec.loader.exec_module(check)

# What the realizer writes for a host whose alex logs in and whose push key runs a receiver.
BASE = """Port 2222
AuthorizedKeysFile /etc/ssh/authorized_keys.d/%u
AllowUsers alex push
PasswordAuthentication no
KbdInteractiveAuthentication no
PermitRootLogin no
"""
EXPECTED = {
    "host": "desk",
    "port": 2222,
    "passwords": False,
    "homeKeys": False,
    "root": False,
    "local": ["100.64.0.3", "192.168.1.3", "fd00::3"],
    "others": ["extra"],
    "logins": [
        {"name": "alex", "command": None, "addrs": ["100.64.0.1", "fd00::1"]},
        {"name": "push", "command": None, "addrs": ["100.64.0.1"]},
    ],
}

CASES = [
    ("as declared", BASE, EXPECTED, 0),
    ("a forced command fleet.json declares", BASE + "Match User push\n  ForceCommand /nix/store/x/bin/receive srv\n",
     {**EXPECTED, "logins": [EXPECTED["logins"][0], {"name": "push", "command": "receive srv", "addrs": ["100.64.0.1"]}]}, 0),
    ("passwords back on in Match All", BASE + "Match All\n  PasswordAuthentication yes\n", EXPECTED, 2),
    ("home keys in Match All", BASE + "Match All\n  AuthorizedKeysFile none\n", EXPECTED, 2),
    ("a ListenAddress on another port", BASE + "ListenAddress 127.0.0.1:2223\n", EXPECTED, 2),
    ("a Port with a comment after it", "Port 2223 # moved\n" + BASE, EXPECTED, 2),
    ("a forced command nothing declares", BASE + "Match User alex\n  ForceCommand /bin/false\n", EXPECTED, 1),
    ("a commented forced command", BASE + "Match User alex\n  # ForceCommand /bin/false\n", EXPECTED, 0),
    ("keys from home directories", "AuthorizedKeysFile .ssh/authorized_keys\n" + BASE, EXPECTED, 2),
    ("no keys for one account", BASE + "Match User alex\n  PubkeyAuthentication no\n", EXPECTED, 1),
    ("a limit from some addresses", BASE + "Match Address 100.64.0.0/10\n  DenyUsers alex\n", EXPECTED, 2),
    ("every account", BASE.replace("AllowUsers alex push\n", ""), EXPECTED, 3),
    ("a second AllowUsers line", BASE + "AllowUsers extra\n", EXPECTED, 3),
    ("an account let in by its own Match block", BASE + "Match User extra\n  AllowUsers extra\n", EXPECTED, 1),
    ("home keys beside the managed ones", "AuthorizedKeysFile %h/.ssh/authorized_keys /etc/ssh/authorized_keys.d/%u\n" + BASE,
     {**EXPECTED, "homeKeys": True}, 0),
    ("home keys instead of the managed ones", "AuthorizedKeysFile .ssh/authorized_keys\n" + BASE, {**EXPECTED, "homeKeys": True}, 2),
    ("two keys for one login", BASE + "AuthenticationMethods publickey,publickey\n", EXPECTED, 2),
    ("no keys on the port", BASE + "Match LocalPort 2222\n  PubkeyAuthentication no\n", EXPECTED, 2),
    ("no keys from a client by its name", BASE + "Match Host 100.64.0.1\n  PubkeyAuthentication no\n", EXPECTED, 2),
    ("no keys on the host's address", BASE + "Match LocalAddress 100.64.0.3\n  PubkeyAuthentication no\n", EXPECTED, 2),
    ("no keys on the host's other address", BASE + "Match LocalAddress 192.168.1.3\n  PubkeyAuthentication no\n", EXPECTED, 2),
    ("an account let in from one client only", BASE.replace("AllowUsers alex push", "AllowUsers alex@100.64.0.1 push"), EXPECTED, 3),
    ("an undeclared account let in from a later address", BASE + "Match User extra Address fd00::1\n  AllowUsers extra\n", EXPECTED, 1),
]

# Lines the probes can't see, read from the configuration's text.
TEXT_CASES = [
    ("a forced command in a Match block", BASE + "Match User push\n  ForceCommand /bin/receive\n", 0),
    ("an account let in from an address fleet.json doesn't list", BASE + "Match Address 192.168.1.50\n  AllowUsers extra\n", 1),
    ("a group let in for every connection", BASE + "Match All\n  allowgroups=wheel\n", 1),
    ("an include", BASE + "Include /etc/ssh/sshd_config.d/*.conf\n", 1),
    ("a commented include", BASE + "# Include /etc/ssh/sshd_config.d/*.conf\n", 0),
    ("a quoted keyword in a Match block", BASE + 'Match All\n  "AllowUsers" extra\n', 1),
    ("empty quotes after a keyword", BASE + 'Include"" /etc/ssh/sshd_config.d/*.conf\n', 1),
    ("a NUL byte joining two lines", BASE + "LogLevel INFO\0\nMatch All\n", 1),
    ("a carriage return inside a comment", BASE + "# moved\rInclude /etc/ssh/extra.conf\n", 0),
    ("a keyword with digits", BASE + "X11Forwarding no\n", 0),
]


def main():
    sshd = shutil.which("sshd")
    failed = 0
    with tempfile.TemporaryDirectory() as tmp:
        for name, text, count in TEXT_CASES:
            config = os.path.join(tmp, "sshd_config")
            with open(config, "w", newline="") as f:
                f.write(text)
            found = check.unprobed("desk", config)
            if len(found) != count:
                print(f"{name}: {len(found)} problems, expected {count}: {json.dumps(found)}", file=sys.stderr)
                failed += 1
        key = os.path.join(tmp, "key")
        subprocess.run(["ssh-keygen", "-q", "-t", "ed25519", "-N", "", "-f", key], check=True)
        for name, text, expected, count in CASES:
            config = os.path.join(tmp, "sshd_config")
            with open(config, "w") as f:
                f.write(f"HostKey {key}\n{text}")
            found = check.problems(expected, lambda *connection: check.ask(sshd, config, key, *connection))
            if len(found) != count:  # one per account and problem
                print(f"{name}: {len(found)} problems, expected {count}: {json.dumps(found)}", file=sys.stderr)
                failed += 1
    if failed:
        sys.exit(1)
    print(f"{len(CASES) + len(TEXT_CASES)} sshd cases pass")


if __name__ == "__main__":
    main()
