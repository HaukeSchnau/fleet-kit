"""sshd-check.py against configurations laid out as a Mac's, with the sshd on PATH. Exits 1 on a failure.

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

MANAGED = "/bin/cat /etc/ssh/nix_authorized_keys.d/%u"
ALEX = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIGMOt9nerEV9o3Q1EwpHeIuoB71nAs6KTu/MSw6fOgpV"
OTHER = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIKiQI0RBRkDoLtN2hMaUA9LzpIs5Y5DmkUhXKluBBJOm"
# What the realizer writes into nix-darwin's file for a Mac whose alex logs in.
REALIZED = """PasswordAuthentication no
KbdInteractiveAuthentication no
PermitRootLogin no
AuthorizedKeysFile none
AllowUsers alex
"""
EXPECTED = {
    "host": "laptop",
    "port": 22,
    "listens": False,
    "followIncludes": True,
    "passwords": False,
    "homeKeys": False,
    "root": False,
    "managed": {"command": MANAGED, "user": "nobody"},
    "local": ["100.64.0.4"],
    "others": [],
    "logins": [{"name": "alex", "command": None, "addrs": ["100.64.0.1", "fd00::1"], "keys": [ALEX]}],
}


def written(user, command, login):
    """The AuthorizedKeysCommand as nix-darwin's file for alex makes it print."""
    return check.keys_in(f"{ALEX} alex@laptop\n\n")


# (name, nix-darwin's file, expected, what the command prints, problems): one problem per account and kind.
CASES = [
    ("as declared", REALIZED, EXPECTED, written, 0),
    ("macOS's settings", "", EXPECTED, written, 5),
    ("passwords back on in Match All", REALIZED + "Match All\n  PasswordAuthentication yes\n", EXPECTED, written, 1),
    ("keys in home directories", REALIZED.replace("AuthorizedKeysFile none\n", ""), EXPECTED, written, 1),
    ("a home key file named none with spaces", REALIZED.replace("AuthorizedKeysFile none", 'AuthorizedKeysFile " NONE "'), EXPECTED, written, 1),
    ("a home key file named only spaces", REALIZED.replace("AuthorizedKeysFile none", 'AuthorizedKeysFile "   "'), EXPECTED, written, 1),
    ("a home key file named none and a form feed", REALIZED.replace("AuthorizedKeysFile none", 'AuthorizedKeysFile "none\fx"'), EXPECTED, written, 1),
    ("a home key file named none and a carriage return", REALIZED.replace("AuthorizedKeysFile none", 'AuthorizedKeysFile "none\rx"'), EXPECTED, written, 1),
    ("keys in home directories, as declared", REALIZED.replace("AuthorizedKeysFile none\n", ""), {**EXPECTED, "homeKeys": True}, written, 0),
    ("only one key", REALIZED + "AuthenticationMethods publickey\n", EXPECTED, written, 0),
    ("only one key where passwords count", REALIZED.replace(" no\n", " yes\n", 2) + "AuthenticationMethods publickey\n",
     {**EXPECTED, "passwords": True}, written, 1),
    ("two keys", REALIZED + "AuthenticationMethods publickey,publickey\n", EXPECTED, written, 1),
    ("a quoted no", REALIZED.replace("PasswordAuthentication no", "PasswordAuthentication 'no'"), EXPECTED, written, 0),
    ("every account", REALIZED.replace("AllowUsers alex\n", ""), EXPECTED, written, 1),
    ("root's keys", REALIZED.replace("PermitRootLogin no", "PermitRootLogin prohibit-password"), EXPECTED, written, 1),
    ("a forced command nothing declares", REALIZED + "Match User alex\n  ForceCommand /bin/false\n", EXPECTED, written, 1),
    ("keys from another command", "AuthorizedKeysCommand /bin/cat /tmp/keys/%u\n" + REALIZED, EXPECTED, written, 1),
    ("the command as another user", "AuthorizedKeysCommandUser root\n" + REALIZED, EXPECTED, written, 1),
    ("no keys from a client", REALIZED + "Match Address 100.64.0.1\n  PubkeyAuthentication no\n", EXPECTED, written, 1),
    ("a key nothing declares beside alex's", REALIZED, EXPECTED, lambda *_: check.keys_in(f"{ALEX}\n{OTHER} x"), 1),
    ("a command that fails", REALIZED, EXPECTED, lambda *_: None, 1),
    ("a key commented out", REALIZED, EXPECTED, lambda *_: check.keys_in(f"#{ALEX}\n"), 1),
    ("alex's key as a certificate authority", REALIZED, EXPECTED, lambda *_: check.keys_in(f"cert-authority {ALEX}\n"), 1),
    ("alex's key with a comment and tabs", REALIZED, EXPECTED, lambda *_: check.keys_in(f"\t{ALEX.replace(' ', chr(9))} alex@x\n"), 0),
    ("alex's key with a no-break space", REALIZED, EXPECTED, lambda *_: check.keys_in(ALEX.replace(" ", "\u00a0")), 1),
    ("a certificate authority for every account", REALIZED + "TrustedUserCAKeys /etc/ssh/ca.pub\n", EXPECTED, written, 1),
    ("host-based logins for a declared account", REALIZED + "Match User alex\n  HostbasedAuthentication yes\n", EXPECTED, written, 1),
    ("two declared keys that sshd reads as one", REALIZED, {**EXPECTED, "logins": [{**EXPECTED["logins"][0], "keys": [ALEX, OTHER]}]},
     lambda *_: check.keys_in(f"{ALEX} alex\r{OTHER}\n"), 1),
]
# A Match line that names a declared account only to look like it: sshd applies the block at an address the
# probes don't ask about, so the scan must refuse it.
DISGUISED = REALIZED + "Match User alex=#example,alex Address 192.0.2.1\n  ForceCommand /bin/x\n"

# Lines the probes can't see, read from the configuration's text and what it includes.
TEXT_CASES = [
    ("as declared", REALIZED, 0),
    ("an account let in from an address fleet.json doesn't list", REALIZED + "Match Address 192.168.1.50\n  AllowUsers guest\n", 1),
    ("passwords from an address fleet.json doesn't list", REALIZED + "Match Address 192.168.1.50\n  PasswordAuthentication yes\n", 1),
    ("a forced command for a declared account", REALIZED + "Match User alex\n  ForceCommand /bin/receive\n", 0),
    ("passwords for every connection", REALIZED + "Match All\n  PasswordAuthentication yes\n", 0),
    ("a forced command from an address fleet.json doesn't list", REALIZED + "Match Address 192.168.1.50\n  ForceCommand /bin/x\n", 1),
    ("no keys from an address fleet.json doesn't list", REALIZED + "Match Address 192.168.1.50\n  PubkeyAuthentication no\n", 1),
    ("a forced command for an account it doesn't declare", REALIZED + "Match User guest\n  ForceCommand none\n", 1),
    ("an account let in by a declared account's block", REALIZED + "Match User alex\n  AllowUsers guest\n", 1),
    ("a declared account's block with a comment", REALIZED + "Match User alex # the receiver\n  ForceCommand /bin/receive\n", 0),
    ("a Match line with an address behind an = and a #", DISGUISED, 1),
    ("Match All in a file included from an address's block", REALIZED + "Match Address 192.168.1.50\n  Include {all}\n", 1),
    ("a quoted keyword", REALIZED + '"AllowUsers" guest\n', 1),
    ("a NUL byte", REALIZED + "LogLevel INFO\0\n", 1),
    ("an include it can't follow", REALIZED + 'Include "/tmp/a b.conf"\n', 1),
    ("an include it follows", REALIZED + "Include {extra}\n", 1),
    ("an include within a Match block", REALIZED + "Match Address 192.168.1.50\n  Include {plain}\n", 1),
    ("a quoted key file name", REALIZED.replace("AuthorizedKeysFile none", 'AuthorizedKeysFile " NONE "'), 1),
]


def layout(tmp, darwin):
    """A Mac's sshd_config, its sshd_config.d with macOS's and nix-darwin's files, and a host key."""
    d = os.path.join(tmp, "sshd_config.d")
    os.makedirs(d, exist_ok=True)
    key = os.path.join(tmp, "key")
    if not os.path.exists(key):
        subprocess.run(["ssh-keygen", "-q", "-t", "ed25519", "-N", "", "-f", key], check=True)
    files = {
        "099-host-keys.conf": f"HostKey {key}\n",
        "100-macos.conf": "AcceptEnv LANG LC_*\n",
        "100-nix-darwin.conf": darwin,
        "101-authorized-keys.conf": f"AuthorizedKeysCommand {MANAGED}\nAuthorizedKeysCommandUser nobody\n",
    }
    for name, text in files.items():
        with open(os.path.join(d, name), "w", newline="") as f:
            f.write(text)
    with open(os.path.join(tmp, "extra.conf"), "w") as f:
        f.write("Match User guest\n  AllowUsers guest\n")
    with open(os.path.join(tmp, "plain.conf"), "w") as f:
        f.write("PasswordAuthentication yes\n")
    with open(os.path.join(tmp, "all.conf"), "w") as f:
        f.write("Match All\n  ForceCommand /bin/x\n")
    config = os.path.join(tmp, "sshd_config")
    with open(config, "w") as f:
        f.write(f"Include {d}/*\nAuthorizedKeysFile .ssh/authorized_keys\nSubsystem sftp /usr/libexec/sftp-server\n")
    return config


def main():
    sshd = shutil.which("sshd")
    failed = 0
    with tempfile.TemporaryDirectory() as tmp:
        for name, text, count in TEXT_CASES:
            config = layout(tmp, text.replace("{extra}", os.path.join(tmp, "extra.conf")).replace("{plain}", os.path.join(tmp, "plain.conf")).replace("{all}", os.path.join(tmp, "all.conf")))
            found = check.unprobed("laptop", config, {"alex"}, True)
            if len(found) != count:
                print(f"{name}: {len(found)} problems, expected {count}: {json.dumps(found)}", file=sys.stderr)
                failed += 1
        for name, text, expected, keys_for, count in CASES:
            config = layout(tmp, text)
            found = check.problems(expected, lambda *connection: check.ask(sshd, config, None, *connection), keys_for)
            if len(found) != count:
                print(f"{name}: {len(found)} problems, expected {count}: {json.dumps(found)}", file=sys.stderr)
                failed += 1
        # The command's output as sshd reads it: a bare CR inside a line doesn't end it.
        real = check.subprocess.run
        check.subprocess.run = lambda *a, **k: subprocess.CompletedProcess(a, 0, f"{ALEX} alex\r{OTHER}\n".encode(), b"")
        try:
            got = check.run_command("nobody", MANAGED, "alex")
        finally:
            check.subprocess.run = real
        if got != [ALEX]:
            print(f"run_command read {got}, expected alex's key alone", file=sys.stderr)
            failed += 1
        config = layout(tmp, DISGUISED)
        forced = check.ask(sshd, config, None, "alex", "192.0.2.1", None, 22).get("forcecommand")
        if forced != ["/bin/x"]:
            print(f"sshd forces {forced} at 192.0.2.1 with the disguised Match line, expected /bin/x", file=sys.stderr)
            failed += 1
    if failed:
        sys.exit(1)
    print(f"{len(CASES) + len(TEXT_CASES) + 2} darwin sshd cases pass")


if __name__ == "__main__":
    main()
