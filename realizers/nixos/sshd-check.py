"""Asks sshd what it does for each account the fleet model declares, and fails when it differs.

`sshd -T -C` prints the settings one connection gets, its Match blocks applied, so nothing here reads
sshd_config. A throwaway host key (-h) lets it run without the host's keys.

Usage: sshd-check.py <sshd> <sshd_config> <host key> <expected.json>
expected.json: {host, port, passwords, homeKeys, root, local, others, logins: [{name, command, addrs}]}:
`command` is the program by name and its arguments that sshd forces for the account, or null;
`local` the host's own addresses; `others` its accounts that don't log in, which sshd must refuse.
"""

import fnmatch
import json
import subprocess
import sys

MANAGED = "/etc/ssh/authorized_keys.d/%u"


def ask(sshd, config, key, user, addr, laddr, lport):
    """The settings sshd gives `user` connecting from `addr` to `laddr`:`lport`, by lowercase keyword.

    With UseDNS off, sshd matches `Match Host` against the client's address."""
    spec = f"user={user},host={addr},addr={addr},lport={lport}" + (f",laddr={laddr}" if laddr else "")
    run = subprocess.run([sshd, "-T", "-f", config, "-h", key, "-C", spec], capture_output=True, text=True)
    if run.returncode != 0:
        sys.exit(f"sshd -T fails for {spec}: {run.stderr.strip()}")
    settings = {}
    for line in run.stdout.splitlines():
        keyword, _, value = line.partition(" ")
        settings.setdefault(keyword.lower(), []).append(value)
    return settings


def program(command):
    """A forced command as the model names it: the program without its directory, and its arguments."""
    first, _, rest = command.partition(" ")
    return f"{first.rsplit('/', 1)[-1]} {rest}".strip()


def problems(expected, settings_for):
    """What differs, one line per account and problem, with the addresses it shows from.

    settings_for(user, addr, laddr, lport) returns sshd's settings for that connection."""
    found = {}
    declared = {login["name"] for login in expected["logins"]}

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
        for addr, laddr in connections(login["addrs"]):
            s, allowed = ask(login["name"], addr, laddr)

            def one(keyword):
                return s.get(keyword, [None])[0]

            def wrong(what):
                found.setdefault((login["name"], what), []).append(f"{addr} to {laddr}" if laddr else addr)

            ports = sorted({int(a.rsplit(":", 1)[1]) for a in s.get("listenaddress", [])})
            if ports != [expected["port"]]:
                wrong(f"listens on {ports}, but fleet.json says port {expected['port']}")
            # Every entry names a declared account whole, without patterns or a client after @.
            if not allowed:
                wrong("lets in every account with a key, not only the ones fleet.json declares")
            elif login["name"] not in allowed:
                wrong(f"doesn't let it in (AllowUsers {' '.join(allowed)})")
            for entry in allowed:
                if entry not in declared:
                    wrong(f"AllowUsers has {entry}, which isn't an account fleet.json declares")
            for keyword in ("denyusers", "denygroups", "allowgroups"):
                if keyword in s:
                    wrong(f"{keyword} {' '.join(s[keyword])}, which fleet.json doesn't say")
            password = "yes" if expected["passwords"] else "no"
            for keyword in ("passwordauthentication", "kbdinteractiveauthentication"):
                if one(keyword) != password:
                    wrong(f"{keyword} {one(keyword)}, but fleet.json says passwords = {str(expected['passwords']).lower()}")
            if one("pubkeyauthentication") != "yes":
                wrong(f"pubkeyauthentication {one('pubkeyauthentication')}, so no key logs in")
            if one("authenticationmethods") not in (None, "any"):
                wrong(f"authenticationmethods {one('authenticationmethods')}, but one key of fleet.json's logs in")
            files = (one("authorizedkeysfile") or "").split()
            if MANAGED not in files:
                wrong(f"AuthorizedKeysFile {' '.join(files) or 'none'} leaves out {MANAGED}, where its keys are")
            elif any(f != MANAGED for f in files) != expected["homeKeys"]:
                wrong(
                    f"AuthorizedKeysFile {' '.join(files)}, but fleet.json says homeKeys = "
                    f"{str(expected['homeKeys']).lower()}"
                )
            if one("authorizedkeyscommand") not in (None, "none"):
                wrong(f"keys also come from AuthorizedKeysCommand {one('authorizedkeyscommand')}")
            # sshd -T prints `none` for no forced command, and sshd clears a literal `ForceCommand none`.
            forced = one("forcecommand")
            got = None if forced in (None, "none") else program(forced)
            if got != login["command"]:
                wrong(f"runs {got or 'what the client asks'}, but fleet.json says {login['command'] or 'what the client asks'}")
            root = "prohibit-password" if expected["root"] else "no"
            if one("permitrootlogin") != root:
                wrong(f"permitrootlogin {one('permitrootlogin')}, but fleet.json says {root}")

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
    sshd, config, key, expected_path = sys.argv[1:5]
    with open(expected_path) as f:
        expected = json.load(f)
    found = problems(expected, lambda *connection: ask(sshd, config, key, *connection))
    for problem in found:
        print(f"fleet.json: {problem}", file=sys.stderr)
    sys.exit(1 if found else 0)


if __name__ == "__main__":
    main()
