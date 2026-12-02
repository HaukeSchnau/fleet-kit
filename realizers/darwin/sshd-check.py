"""Asks a Mac's own sshd what it does for each account the fleet model declares, and fails when it differs.

It runs as root at the end of the Mac's activation, against macOS's sshd_config and every file it
includes, since a Mac's sshd reads files that no switch writes. `sshd -T -C` prints the settings one
connection gets, its Match blocks applied, so the probes don't parse sshd_config. Only `unprobed` reads
the files' text, for lines no probe can see. launchd holds sshd's socket, so its ListenAddress and Port
don't count. sshd lets in only the accounts its global AllowUsers names, so the probes ask about the
declared ones only.

It also runs the AuthorizedKeysCommand as the user sshd runs it as, and compares the keys it prints
with the model's: nix-darwin writes them into a file only that command reads.

Usage: sshd-check.py <sshd> <sshd_config> <expected.json>
expected.json: {host, passwords, homeKeys, root, managed, managedUser, local, logins: [{name, command,
addrs, keys}]}: `managed` is the AuthorizedKeysCommand that reads the keys nix-darwin writes, which sshd
runs as `managedUser`; `command` the program by name and its arguments that sshd forces for the account,
or null; `keys` the account's key lines; `local` the Mac's own addresses.
"""

import glob
import json
import os
import re
import subprocess
import sys

# OpenSSH's own limit on nested Include.
INCLUDE_DEPTH = 16
# Who may log in, which no Match block may change.
ACCESS = {"allowusers", "allowgroups", "denyusers", "denygroups"}
# Other ways in, which the model never describes: each must have the value that turns it off, where this
# sshd has it at all.
OFF = {
    "permitemptypasswords": "no", "hostbasedauthentication": "no", "gssapiauthentication": "no",
    "kerberosauthentication": "no", "trustedusercakeys": "none", "authorizedprincipalsfile": "none",
    "authorizedprincipalscommand": "none",
}
# How a login authenticates and what it runs, which the probes compare, so only a Match block the probes
# see may change them.
SCOPED = ACCESS | {
    "passwordauthentication", "kbdinteractiveauthentication", "challengeresponseauthentication",
    "permitemptypasswords", "pubkeyauthentication", "authenticationmethods", "permitrootlogin",
    "hostbasedauthentication", "authorizedkeysfile", "authorizedkeyscommand", "authorizedkeyscommanduser",
    "authorizedprincipalsfile", "authorizedprincipalscommand", "authorizedprincipalscommanduser",
    "trustedusercakeys", "gssapiauthentication", "kerberosauthentication", "forcecommand",
}
# An authorized_keys entry: its options, which may quote spaces, its type and its key, then a comment,
# separated by spaces and tabs only, as sshd separates them.
ENTRY = re.compile(r'(?:((?:[^ \t"]|"[^"]*")+)[ \t]+)?((?:ssh|ecdsa|sk)-[^ \t]+)[ \t]+([A-Za-z0-9+/]+=*)(?:[ \t].*)?')


def ask(sshd, config, user, addr, laddr):
    """The settings sshd gives `user` connecting from `addr` to `laddr`, by lowercase keyword."""
    spec = f"user={user},host={addr},addr={addr},lport=22" + (f",laddr={laddr}" if laddr else "")
    run = subprocess.run([sshd, "-T", "-f", config, "-C", spec], capture_output=True, text=True)
    if run.returncode != 0:
        sys.exit(f"sshd -T fails for {spec}: {run.stderr.strip()}")
    settings = {}
    for line in run.stdout.splitlines():
        keyword, _, value = line.partition(" ")
        settings.setdefault(keyword.lower(), []).append(value)
    return settings


def keys_in(text):
    """The entries sshd takes from authorized_keys text, as "[<options> ]<type> <key>", without comments.

    A line sshd can't read as an entry is kept whole, so it differs from every declared key."""
    entries = set()
    for line in text.split("\n"):
        line = line.lstrip(" \t")
        if not line or line.startswith("#"):
            continue
        m = ENTRY.fullmatch(line)
        entries.add(" ".join(g for g in m.groups() if g) if m else f"unreadable: {line}")
    return sorted(entries)


def run_command(user, command, login):
    """The keys `command` prints for `login`, run as `user` as sshd runs it, or None when it fails."""
    argv = [word.replace("%u", login) for word in command.split()]
    run = subprocess.run(["/usr/bin/sudo", "-n", "-u", user, *argv], capture_output=True, env={"PATH": "/usr/bin:/bin"})
    # As bytes, since text mode would make a bare CR a line break, which sshd doesn't.
    return keys_in(run.stdout.decode("utf-8", "surrogateescape")) if run.returncode == 0 else None


# A Match line the probes see every connection of: `All`, or `User` with plain names, then perhaps a
# comment. Any other spelling counts as one they don't see.
PROBED = re.compile(r"[ \t]*match[ \t]+(?:all|user[ \t]+([A-Za-z0-9_.-]+(?:,[A-Za-z0-9_.-]+)*))(?:[ \t]+#.*)?[ \t]*", re.I)


def probed(line, declared):
    """Whether the probes see every connection a Match line applies to: all of them, or declared accounts'."""
    m = PROBED.fullmatch(line)
    return m is not None and (m[1] is None or all(u in declared for u in m[1].split(",")))


def unprobed(host, path, declared, depth=0, outer=None):
    """Lines that decide who logs in for connections the probes can't name, in `path` and what it includes.

    The probes ask sshd only about the model's addresses and accounts. A Match block can name a client
    or an account they don't, so within one the scan refuses what decides how a login authenticates and
    what it runs, unless the block applies to everything or to declared accounts only (`match` is
    "probed"); in every Match block it refuses who may log in. As in sshd, a Match block lasts to the end
    of its file, and a file included within one is within it too (`outer`), whatever Match it has itself.
    sshd also reads a quoted keyword, and a NUL byte joins two lines for it, so the scan refuses a keyword
    that isn't a letter and then letters or digits, and any NUL, rather than parse them as sshd does."""
    try:
        # sshd reads lines up to LF only; newline="" keeps a bare CR inside its line here too.
        with open(path, newline="") as f:
            text = f.read()
    except OSError as e:
        return [f"{host}'s sshd reads {path}, which the check can't: {e.strerror}"]
    if "\0" in text:
        return [f"{host}'s {path} has a NUL byte, which the check can't read past"]
    found = []
    match = outer
    for number, line in enumerate(text.split("\n"), 1):
        words = line.replace("=", " ", 1).split()
        if not words or words[0].startswith("#"):
            continue
        keyword = words[0].lower()
        where = f"{host}'s {path} line {number}"
        if not (keyword.isascii() and keyword.isalnum() and keyword[0].isalpha()):
            found.append(f"{where} starts with {words[0]}, which the check can't read")
        elif keyword == "include":
            if depth >= INCLUDE_DEPTH or any(c in line for c in "\"'~"):
                found.append(f"{where} includes {' '.join(words[1:])}, which the check can't follow")
                continue
            # As sshd: relative to /etc/ssh, each pattern's matches in order.
            for pattern in words[1:]:
                for included in sorted(glob.glob(pattern if pattern.startswith("/") else os.path.join("/etc/ssh", pattern))):
                    found += unprobed(host, included, declared, depth + 1, match)
        elif keyword == "match":
            match = "probed" if outer != "unprobed" and probed(line, declared) else "unprobed"
        elif (match and keyword in ACCESS) or (match == "unprobed" and keyword in SCOPED):
            found.append(f"{where} sets {words[0]} after a Match block, which the check can't probe")
    return found


def program(command):
    """A forced command as the model names it: the program without its directory, and its arguments."""
    first, _, rest = command.partition(" ")
    return f"{first.rsplit('/', 1)[-1]} {rest}".strip()


def problems(expected, settings_for, keys_for):
    """What differs, one line per account and problem, with the addresses it shows from.

    settings_for(user, addr, laddr) returns sshd's settings for that connection; keys_for(user, command,
    login) the keys the AuthorizedKeysCommand prints for the login, or None when it fails."""
    found = {}
    declared = {login["name"] for login in expected["logins"]}

    def connections(addrs):
        """Each client address with each of the Mac's own addresses of its family it may reach."""
        for addr in addrs:
            family = [a for a in expected["local"] if (":" in a) == (":" in addr)]
            for laddr in family or [None]:
                yield addr, laddr

    for login in expected["logins"]:
        def wrong(what, where="every address"):
            found.setdefault((login["name"], what), []).append(where)

        want = keys_in("\n".join(login["keys"]))
        got = keys_for(expected["managedUser"], expected["managed"], login["name"])
        if "%" in expected["managed"].replace("%u", ""):
            wrong(f"AuthorizedKeysCommand {expected['managed']} has tokens the check can't expand")
        elif got is None:
            wrong(f"{expected['managed']} fails as {expected['managedUser']}, so sshd gets no keys")
        elif got != want:
            wrong(f"{expected['managed']} gives the keys {json.dumps(got)}, but fleet.json declares {json.dumps(want)}")

        for addr, laddr in connections(login["addrs"]):
            s = settings_for(login["name"], addr, laddr)
            allowed = " ".join(s.get("allowusers", [])).split()
            where = f"{addr} to {laddr}" if laddr else addr

            def one(keyword):
                return s.get(keyword, [None])[0]

            # Every entry names a declared account whole, without patterns or a client after @.
            if not allowed:
                wrong("lets in every account with a key, not only the ones fleet.json declares", where)
            elif login["name"] not in allowed:
                wrong(f"doesn't let it in (AllowUsers {' '.join(allowed)})", where)
            for entry in allowed:
                if entry not in declared:
                    wrong(f"AllowUsers has {entry}, which isn't an account fleet.json declares", where)
            for keyword in ("denyusers", "denygroups", "allowgroups"):
                if keyword in s:
                    wrong(f"{keyword} {' '.join(s[keyword])}, which fleet.json doesn't say", where)
            password = "yes" if expected["passwords"] else "no"
            for keyword in ("passwordauthentication", "kbdinteractiveauthentication"):
                if one(keyword) != password:
                    wrong(f"{keyword} {one(keyword)}, but fleet.json says passwords = {str(expected['passwords']).lower()}", where)
            if one("pubkeyauthentication") != "yes":
                wrong(f"pubkeyauthentication {one('pubkeyauthentication')}, so no key logs in", where)
            # One key logs in alone where nothing else does.
            methods = one("authenticationmethods")
            if methods not in (None, "any") and not (methods == "publickey" and not expected["passwords"]):
                wrong(f"authenticationmethods {methods}, but one key of fleet.json's logs in", where)
            files = (one("authorizedkeysfile") or "none").split()
            if (files != ["none"]) != expected["homeKeys"]:
                wrong(
                    f"AuthorizedKeysFile {' '.join(files)}, but fleet.json says homeKeys = "
                    f"{str(expected['homeKeys']).lower()}",
                    where,
                )
            if (one("authorizedkeyscommand"), one("authorizedkeyscommanduser")) != (expected["managed"], expected["managedUser"]):
                wrong(
                    f"keys come from AuthorizedKeysCommand {one('authorizedkeyscommand')} as "
                    f"{one('authorizedkeyscommanduser')}, not {expected['managed']} as {expected['managedUser']}, "
                    "which reads the ones nix-darwin writes",
                    where,
                )
            # sshd -T prints `none` for no forced command, and sshd clears a literal `ForceCommand none`.
            forced = one("forcecommand")
            command = None if forced in (None, "none") else program(forced)
            if command != login["command"]:
                wrong(f"runs {command or 'what the client asks'}, but fleet.json says {login['command'] or 'what the client asks'}", where)
            root = "prohibit-password" if expected["root"] else "no"
            if one("permitrootlogin") != root:
                wrong(f"permitrootlogin {one('permitrootlogin')}, but fleet.json says {root}", where)
            for keyword, off in OFF.items():
                if one(keyword) not in (None, off):
                    wrong(f"{keyword} {one(keyword)}, which fleet.json doesn't describe", where)

    return [
        f"{expected['host']}'s sshd, for {name} from {', '.join(addrs)}: {what}"
        for (name, what), addrs in found.items()
    ]


def main():
    sshd, config, expected_path = sys.argv[1:4]
    with open(expected_path) as f:
        expected = json.load(f)
    found = unprobed(expected["host"], config, {login["name"] for login in expected["logins"]})
    found += problems(expected, lambda *connection: ask(sshd, config, *connection), run_command)
    for problem in found:
        print(f"fleet.json: {problem}", file=sys.stderr)
    sys.exit(1 if found else 0)


if __name__ == "__main__":
    main()
