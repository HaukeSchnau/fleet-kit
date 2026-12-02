"""sshd-check.py against configurations as NixOS writes them, with the sshd on PATH. Exits 1 on a failure.

Usage: sshd-check-test.py <sshd-check.py>"""

import importlib.util
import json
import os
import shutil
import subprocess
import sys
import tempfile

spec = importlib.util.spec_from_file_location("sshd_check", sys.argv[1])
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
    "listens": True,
    "followIncludes": False,
    "passwords": False,
    "homeKeys": False,
    "root": False,
    "managed": {"file": "/etc/ssh/authorized_keys.d/%u"},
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
    ("a home key file named like none", BASE.replace("%u\n", '%u "none none"\n', 1), EXPECTED, 2),
    ("a home key file named only spaces", BASE.replace("%u\n", '%u "   "\n', 1), EXPECTED, 2),
    ("the managed file's name with a form feed after it",
     BASE.replace("AuthorizedKeysFile /etc/ssh/authorized_keys.d/%u", 'AuthorizedKeysFile "/etc/ssh/authorized_keys.d/%u\fx"'), EXPECTED, 2),
    ("the managed file twice", BASE.replace("%u\n", "%u /etc/ssh/authorized_keys.d/%u\n", 1), EXPECTED, 0),
    ("the managed file twice, where home keys count", BASE.replace("%u\n", "%u /etc/ssh/authorized_keys.d/%u\n", 1),
     {**EXPECTED, "homeKeys": True}, 2),
    ("connections refused for a declared account", BASE + "Match User alex\n  RefuseConnection yes\n", EXPECTED, 1),
    ("keys from a command besides the managed file", BASE + "AuthorizedKeysCommand /bin/cat /tmp/keys/%u\nAuthorizedKeysCommandUser nobody\n",
     EXPECTED, 2),
    ("only one key", BASE + "AuthenticationMethods publickey\n", EXPECTED, 0),
    ("only one key where passwords count", BASE.replace(" no\n", " yes\n", 2) + "AuthenticationMethods publickey\n",
     {**EXPECTED, "passwords": True}, 2),
    ("a certificate authority for every account", BASE + "TrustedUserCAKeys /etc/ssh/ca.pub\n", EXPECTED, 2),
    ("host-based logins for a declared account", BASE + "Match User alex\n  HostbasedAuthentication yes\n", EXPECTED, 1),
    ("empty passwords for a declared account", BASE + "Match User push\n  PermitEmptyPasswords yes\n", EXPECTED, 1),
    ("principals from a file", BASE + "AuthorizedPrincipalsFile /etc/ssh/principals/%u\n", EXPECTED, 2),
    ("principals from a command", BASE + "AuthorizedPrincipalsCommand /bin/echo alex\nAuthorizedPrincipalsCommandUser nobody\n",
     EXPECTED, 2),
]
# A Match line that names a declared account only to look like it: sshd applies the block at an address the
# probes don't ask about, so the scan must refuse it.
DISGUISED = BASE + "Match User alex=#example,alex Address 192.0.2.1\n  ForceCommand /bin/x\n"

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
    ("passwords for every connection", BASE + "Match All\n  PasswordAuthentication yes\n", 0),
    ("passwords from an address fleet.json doesn't list", BASE + "Match Address 192.168.1.50\n  PasswordAuthentication yes\n", 1),
    ("a forced command from an address fleet.json doesn't list", BASE + "Match Address 192.168.1.50\n  ForceCommand /bin/x\n", 1),
    ("home keys from an address fleet.json doesn't list",
     BASE + "Match Address 192.168.1.50\n  AuthorizedKeysFile .ssh/authorized_keys\n", 1),
    ("a certificate authority from an address fleet.json doesn't list",
     BASE + "Match Address 192.168.1.50\n  TrustedUserCAKeys /etc/ssh/ca.pub\n", 1),
    ("a forced command for an account it doesn't declare", BASE + "Match User extra\n  ForceCommand none\n", 1),
    ("connections refused for a group", BASE + "Match Group wheel\n  RefuseConnection yes\n", 1),
    ("an account let in by a declared account's block", BASE + "Match User alex\n  AllowUsers extra\n", 1),
    ("a declared account's block with a comment", BASE + "Match User push # the receiver\n  ForceCommand /bin/receive\n", 0),
    ("declared accounts' block", BASE + "Match User alex,push\n  ForceCommand /bin/receive\n", 0),
    ("a Match line with an address behind an = and a #", DISGUISED, 1),
    ("a quoted name that spells the managed file twice",
     BASE.replace("AuthorizedKeysFile /etc/ssh/authorized_keys.d/%u", 'AuthorizedKeysFile "/etc/ssh/authorized_keys.d/%u /etc/ssh/authorized_keys.d/%u"'), 1),
    ("an escaped space in a key file's name", BASE.replace("%u\n", "%u .ssh/a\\ b\n", 1), 1),
    ("a key file in an account's home by ~", BASE.replace("%u\n", "%u ~alex/keys\n", 1), 1),
]


def main():
    sshd = shutil.which("sshd")
    failed = 0
    with tempfile.TemporaryDirectory() as tmp:
        config = os.path.join(tmp, "sshd_config")
        for name, text, count in TEXT_CASES:
            with open(config, "w", newline="") as f:
                f.write(text)
            found = check.unprobed("desk", config, {"alex", "push"}, False)
            if len(found) != count:
                print(f"{name}: {len(found)} problems, expected {count}: {json.dumps(found)}", file=sys.stderr)
                failed += 1
        key = os.path.join(tmp, "key")
        subprocess.run(["ssh-keygen", "-q", "-t", "ed25519", "-N", "", "-f", key], check=True)
        for name, text, expected, count in CASES:
            with open(config, "w") as f:
                f.write(f"HostKey {key}\n{text}")
            found = check.problems(expected, lambda *connection: check.ask(sshd, config, key, *connection), None)
            if len(found) != count:  # one per account and problem
                print(f"{name}: {len(found)} problems, expected {count}: {json.dumps(found)}", file=sys.stderr)
                failed += 1
        # sshd applies the disguised block where the probes don't ask.
        with open(config, "w") as f:
            f.write(f"HostKey {key}\n{DISGUISED}")
        forced = check.ask(sshd, config, key, "alex", "192.0.2.1", None, 2222).get("forcecommand")
        if forced != ["/bin/x"]:
            print(f"sshd forces {forced} at 192.0.2.1 with the disguised Match line, expected /bin/x", file=sys.stderr)
            failed += 1
    if failed:
        sys.exit(1)
    print(f"{len(CASES) + len(TEXT_CASES) + 1} sshd cases pass")


if __name__ == "__main__":
    main()
