"""Asks sshd what it does for each account the fleet model declares, and fails when it differs.

`sshd -T -C` prints the settings one connection gets, its Match blocks applied, so the probes don't
parse sshd_config. Only `unprobed` reads its text, for lines no probe can see. NixOS and nix-darwin run
this one script; expected.json says how their sshd differs:
- NixOS checks the sshd_config it built while the system builds, with a throwaway host key (the last
  argument), since the build can't read the host's. sshd listens itself (`listens`), and reads keys from
  the file NixOS writes (`managed.file`). The file has no Include, and sshd would skip one whose files
  the build can't see, so the scan refuses any (`followIncludes` false).
- A Mac's activation checks its real sshd_config and every file it includes, as root, since macOS's own
  files are ones no switch writes. launchd holds sshd's socket, so sshd's ListenAddress and Port don't
  count. Keys come from nix-darwin's AuthorizedKeysCommand (`managed.command`, run as `managed.user`),
  which the check runs as sshd does and compares with the model's keys.

Usage: sshd-check.py <sshd> <sshd_config> <expected.json> [<host key>]
expected.json: {host, port, listens, followIncludes, passwords, homeKeys, root, managed, local, others,
logins: [{name, command, addrs, keys}]}: `port` is where clients reach sshd; `managed` is {file} or
{command, user}; `command` the program by name and its arguments that sshd forces for the account, or
null; `keys` the account's key lines, which only a managed command's are compared with; `local` the
host's own addresses; `others` its accounts that don't log in, which sshd must refuse.
"""

import fnmatch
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
# Whether and how a login authenticates and what it runs, which the probes compare, so only a Match block
# the probes see may change them.
SCOPED = ACCESS | {
    "passwordauthentication", "kbdinteractiveauthentication", "challengeresponseauthentication",
    "permitemptypasswords", "pubkeyauthentication", "authenticationmethods", "permitrootlogin",
    "hostbasedauthentication", "authorizedkeysfile", "authorizedkeyscommand", "authorizedkeyscommanduser",
    "authorizedprincipalsfile", "authorizedprincipalscommand", "authorizedprincipalscommanduser",
    "trustedusercakeys", "gssapiauthentication", "kerberosauthentication", "forcecommand", "refuseconnection",
}
# An authorized_keys entry: its options, which may quote spaces, its type and its key, then a comment,
# separated by spaces and tabs only, as sshd separates them.
ENTRY = re.compile(r'(?:((?:[^ \t"]|"[^"]*")+)[ \t]+)?((?:ssh|ecdsa|sk)-[^ \t]+)[ \t]+([A-Za-z0-9+/]+=*)(?:[ \t].*)?')
# A Match line the probes see every connection of: `All`, or `User` with plain names, then perhaps a
# comment. Any other spelling counts as one they don't see.
PROBED = re.compile(r"[ \t]*match[ \t]+(?:all|user[ \t]+([A-Za-z0-9_.-]+(?:,[A-Za-z0-9_.-]+)*))(?:[ \t]+#.*)?[ \t]*", re.I)


def ask(sshd, config, key, user, addr, laddr, lport):
    """The settings sshd gives `user` connecting from `addr` to `laddr`:`lport`, by lowercase keyword.

    With UseDNS off, sshd matches `Match Host` against the client's address. `key` is a host key for an
    sshd that can't read the host's own, or None."""
    spec = f"user={user},host={addr},addr={addr},lport={lport}" + (f",laddr={laddr}" if laddr else "")
    hostkey = ["-h", key] if key else []
    run = subprocess.run([sshd, "-T", "-f", config, *hostkey, "-C", spec], capture_output=True)
    if run.returncode != 0:
        sys.exit(f"sshd -T fails for {spec}: {run.stderr.decode(errors='replace').strip()}")
    settings = {}
    # As bytes, split at LF only: sshd ends its lines there, and a quoted value may hold a CR or a form feed.
    for line in filter(None, run.stdout.decode("utf-8", "surrogateescape").split("\n")):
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


def probed(line, declared):
    """Whether the probes see every connection a Match line applies to: all of them, or declared accounts'."""
    m = PROBED.fullmatch(line)
    return m is not None and (m[1] is None or all(u in declared for u in m[1].split(",")))


def unprobed(host, path, declared, follow, depth=0, outer=None):
    """Lines that decide who logs in for connections the probes can't name, in `path` and what it includes.

    The probes ask sshd only about the model's addresses and accounts. A Match block can name a client
    or an account they don't, so within one the scan refuses what decides how a login authenticates and
    what it runs, unless the block applies to everything or to declared accounts only (`match` is
    "probed"); in every Match block it refuses who may log in. As in sshd, a Match block lasts to the end
    of its file, and a file included within one is within it too (`outer`), whatever Match it has itself.
    An Include is followed where `follow` says so, and refused elsewhere.
    sshd also reads a quoted keyword, and a NUL byte joins two lines for it, so the scan refuses a keyword
    that isn't a letter and then letters or digits, and any NUL, rather than parse them as sshd does.
    sshd -T prints AuthorizedKeysFile's names joined by spaces, after the quotes, backslashes and `~user`
    that let a name hold spaces are gone, so the scan refuses those on its lines, and the probes can tell
    the names apart."""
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
            if not follow or depth >= INCLUDE_DEPTH or any(c in line for c in "\"'~"):
                found.append(f"{where} includes {' '.join(words[1:])}, which the check can't follow")
                continue
            # As sshd: relative to /etc/ssh, each pattern's matches in order.
            for pattern in words[1:]:
                for included in sorted(glob.glob(pattern if pattern.startswith("/") else os.path.join("/etc/ssh", pattern))):
                    found += unprobed(host, included, declared, follow, depth + 1, match)
        elif keyword == "authorizedkeysfile" and any(c in line for c in "\"'\\~"):
            found.append(f"{where} quotes, escapes or expands a name in {words[0]}, which the check can't tell apart")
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

    settings_for(user, addr, laddr, lport) returns sshd's settings for that connection; keys_for(user,
    command, login) the keys a managed AuthorizedKeysCommand prints for the login, or None when it fails."""
    found = {}
    declared = {login["name"] for login in expected["logins"]}
    managed = expected["managed"]

    def connections(addrs):
        """Each client address with each of the host's own addresses of its family it may reach."""
        for addr in addrs:
            family = [a for a in expected["local"] if (":" in a) == (":" in addr)]
            for laddr in family or [None]:
                yield addr, laddr

    def ask(user, addr, laddr):
        s = settings_for(user, addr, laddr, expected["port"])
        return s, " ".join(s.get("allowusers", [])).split()

    for login in expected["logins"]:
        def wrong(what, where="every address"):
            found.setdefault((login["name"], what), []).append(where)

        if "command" in managed:
            want = keys_in("\n".join(login["keys"]))
            got = keys_for(managed["user"], managed["command"], login["name"])
            if "%" in managed["command"].replace("%u", ""):
                wrong(f"AuthorizedKeysCommand {managed['command']} has tokens the check can't expand")
            elif got is None:
                wrong(f"{managed['command']} fails as {managed['user']}, so sshd gets no keys")
            elif got != want:
                wrong(f"{managed['command']} gives the keys {json.dumps(got)}, but fleet.json declares {json.dumps(want)}")

        for addr, laddr in connections(login["addrs"]):
            s, allowed = ask(login["name"], addr, laddr)
            where = f"{addr} to {laddr}" if laddr else addr

            def one(keyword):
                return s.get(keyword, [None])[0]

            if expected["listens"]:
                ports = sorted({int(a.rsplit(":", 1)[1]) for a in s.get("listenaddress", [])})
                if ports != [expected["port"]]:
                    wrong(f"listens on {ports}, but fleet.json says port {expected['port']}", where)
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
            if one("refuseconnection") not in (None, "no"):
                wrong(f"refuseconnection {one('refuseconnection')}, so sshd ends its connections", where)
            # One key logs in alone where nothing else does.
            methods = one("authenticationmethods")
            if methods not in (None, "any") and not (methods == "publickey" and not expected["passwords"]):
                wrong(f"authenticationmethods {methods}, but one key of fleet.json's logs in", where)
            # sshd -T joins the files with single spaces and prints them without their quotes, so a name may
            # hold spaces or be only spaces, which leave empty words here. Only a value of exactly `none`, or
            # of the managed file alone, perhaps more than once, reads no other file.
            value = one("authorizedkeysfile") or "none"
            entries = set(value.split(" "))
            if "file" in managed and managed["file"] not in entries:
                wrong(f"AuthorizedKeysFile {value!r} leaves out {managed['file']}, where its keys are", where)
            elif (value.lower() != "none" and entries != {managed.get("file")}) != expected["homeKeys"]:
                wrong(f"AuthorizedKeysFile {value!r}, but fleet.json says homeKeys = {str(expected['homeKeys']).lower()}", where)
            keys_command = (one("authorizedkeyscommand"), one("authorizedkeyscommanduser"))
            if "command" in managed and keys_command != (managed["command"], managed["user"]):
                wrong(
                    f"keys come from AuthorizedKeysCommand {keys_command[0]} as {keys_command[1]}, not "
                    f"{managed['command']} as {managed['user']}, which reads the ones the system writes",
                    where,
                )
            elif "file" in managed and keys_command[0] not in (None, "none"):
                wrong(f"keys also come from AuthorizedKeysCommand {keys_command[0]}", where)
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

    # Every other account, from every address a declared one may log in from.
    addrs = sorted({addr for login in expected["logins"] for addr in login["addrs"]})
    for other in expected["others"]:
        for addr, laddr in connections(addrs):
            _, allowed = ask(other, addr, laddr)
            if not allowed or any(fnmatch.fnmatchcase(other, p.split("@", 1)[0]) for p in allowed):
                where = f"{addr} to {laddr}" if laddr else addr
                found.setdefault((other, "lets it in, though fleet.json doesn't declare it"), []).append(where)

    return [
        f"{expected['host']}'s sshd, for {name} from {', '.join(addrs)}: {what}"
        for (name, what), addrs in found.items()
    ]


def main():
    sshd, config, expected_path = sys.argv[1:4]
    key = sys.argv[4] if len(sys.argv) > 4 else None
    with open(expected_path) as f:
        expected = json.load(f)
    declared = {login["name"] for login in expected["logins"]}
    found = unprobed(expected["host"], config, declared, expected["followIncludes"])
    found += problems(expected, lambda *connection: ask(sshd, config, key, *connection), run_command)
    for problem in found:
        print(f"fleet.json: {problem}", file=sys.stderr)
    sys.exit(1 if found else 0)


if __name__ == "__main__":
    main()
