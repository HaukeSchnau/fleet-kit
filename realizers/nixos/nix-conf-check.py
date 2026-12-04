"""Asks Nix what a host's nix.conf and machines file amount to, and fails where that differs from the model.

It reads both where the system installs them, below its /etc tree. `nix config show` reads nix.conf as
the daemon does: settings under any of their names, `extra-` ones appended, later lines over earlier
ones, whatever a module wrote into the file. `builders` defaults to the machines file beside nix.conf,
so the check puts both files in one directory and reads the machines file only when Nix would, as Nix
splits it (machines.cc): `#` to the end of a line is a comment, and entries are separated by newlines or
semicolons.

Usage: nix-conf-check.py <nix> <the system's etc directory> <expected.json>
expected.json: {host, substituters, keys, trustedUsers, maxJobs ("auto" or a number), cores, sandbox,
minFree, maxFree, features (null: not checked), signing (the key files it signs with), hook (the
post-build hook, "" for none), builders:
[{address, port, program?, user, systems, maxJobs, speedFactor, features, keyFile (null: not checked),
publicHostKey?}]}.
"""

import base64
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile


def show(nix, directory):
    """Every setting's value, as Nix reads the nix.conf in `directory` and nothing else."""
    env = {
        "PATH": os.environ.get("PATH", ""),
        "HOME": directory,
        "NIX_CONF_DIR": directory,
        "NIX_USER_CONF_FILES": os.path.join(directory, "none"),
        "XDG_CONFIG_HOME": directory,
    }
    run = subprocess.run(
        [nix, "--extra-experimental-features", "nix-command", "config", "show", "--json", "--no-net"],
        capture_output=True, text=True, env=env,
    )
    if run.returncode != 0:
        sys.exit(f"nix config show fails: {run.stderr.strip()}")
    return {k: v["value"] for k, v in json.loads(run.stdout).items()}


def key(pin):
    """A pinned host key without its comment, which ssh ignores."""
    return " ".join(base64.b64decode(pin).decode().split()[:2])


def entries(text):
    """The machines file's entries, as Nix splits them."""
    for line in text.split("\n"):
        for entry in line.split("#", 1)[0].split(";"):
            if entry.strip():
                yield entry.strip()


def machine(line):
    fields = line.split()
    if len(fields) > 8:
        return {"entry": line}
    fields += ["-"] * (8 - len(fields))
    m = re.fullmatch(r"ssh-ng://(?:([^@]+)@)?(\[[^]]+\]|[^:?]+)(?::(\d+))?(?:\?(.*))?", fields[0])
    if not m:
        return {"uri": fields[0]}
    user, address, port, query = m.groups()
    program = query[len("remote-program="):] if query and query.startswith("remote-program=") else None
    return {
        "address": address.strip("[]"),
        "port": int(port or 22),
        "program": program,
        "options": bool(query) and program is None,
        "user": user,
        "systems": fields[1].split(","),
        "keyFile": None if fields[2] == "-" else fields[2],
        "maxJobs": int(fields[3]) if fields[3] != "-" else 1,
        "speedFactor": int(fields[4]) if fields[4] != "-" else 1,
        "features": sorted(set(fields[5].split(","))) if fields[5] != "-" else [],
        "mandatory": [] if fields[6] == "-" else fields[6].split(","),
        "hostKey": None if fields[7] == "-" else key(fields[7]),
    }


def wanted(b):
    return {
        "address": b["address"],
        "port": b["port"],
        "program": b.get("program"),
        "options": False,
        "user": b["user"],
        "systems": b["systems"],
        "keyFile": b["keyFile"],
        "maxJobs": b["maxJobs"],
        "speedFactor": b["speedFactor"],
        "features": sorted(set(b["features"])),
        "mandatory": [],
        "hostKey": key(b["publicHostKey"]) if "publicHostKey" in b else None,
    }


def check(nix, etc, expected):
    """The differences between what Nix reads and the model, as messages."""
    problems = []
    conf, machines = os.path.join(etc, "nix", "nix.conf"), os.path.join(etc, "nix", "machines")
    if not os.path.exists(conf):
        return ["the system installs no /etc/nix/nix.conf"]
    if not os.path.exists(machines):
        machines = "-"
    with open(conf) as f:
        text = f.read()
    jobs = None
    for line in text.splitlines():
        # nix.conf's comments start at `#`, anywhere on a line.
        line = line.split("#", 1)[0]
        if re.match(r"\s*!?include\s", line):
            problems.append(f"nix.conf includes another file, which no switch writes or sees: {line.strip()}")
        m = re.match(r"\s*(?:build-)?max-jobs\s*=\s*(\S*)", line)
        if m:
            jobs = m.group(1)
    with tempfile.TemporaryDirectory() as tmp:
        live, reference = os.path.join(tmp, "live"), os.path.join(tmp, "reference")
        os.mkdir(live)
        os.mkdir(reference)
        shutil.copy(conf, os.path.join(live, "nix.conf"))
        if machines != "-":
            shutil.copy(machines, os.path.join(live, "machines"))
        with open(os.path.join(reference, "nix.conf"), "w") as f:
            f.write("max-jobs = auto\n")
        got = show(nix, live)
        defaults = show(nix, reference)

        def differ(name, have, want):
            if have != want:
                problems.append(f"{name} is {json.dumps(have)}; fleet.json gives {json.dumps(want)}")

        e = expected
        differ("substituters", got["substituters"], e["substituters"])
        differ("trusted-public-keys", sorted(set(got["trusted-public-keys"])), sorted(set(e["keys"])))
        extra = [s for s in got["trusted-substituters"] if s not in e["substituters"]]
        differ("trusted-substituters beyond the substituters", extra, [])
        differ("trusted-users", sorted(set(got["trusted-users"])), sorted(set(e["trustedUsers"])))
        # Nix resolves "auto" to the CPUs here, which a fixed number may equal, so the assignment counts too.
        if e["maxJobs"] == "auto" or jobs == "auto":
            differ("max-jobs", jobs, e["maxJobs"] if e["maxJobs"] == "auto" else str(e["maxJobs"]))
        else:
            differ("max-jobs", got["max-jobs"], e["maxJobs"])
        differ("cores", got["cores"], e["cores"])
        differ("sandbox", got["sandbox"], e["sandbox"])
        differ("min-free", got["min-free"], defaults["min-free"] if e["minFree"] is None else e["minFree"])
        differ("max-free", got["max-free"], defaults["max-free"] if e["maxFree"] is None else e["maxFree"])
        if e["features"] is not None:
            differ("system-features", sorted(set(got["system-features"])), sorted(set(e["features"])))
        differ("secret-key-files", got["secret-key-files"], e["signing"])
        differ("post-build-hook", got["post-build-hook"], e["hook"])

        default = "@" + os.path.join(live, "machines")
        if got["builders"] not in ("", default):
            problems.append(f"builders is {json.dumps(got['builders'])}, so Nix doesn't read the machines file")
        lines = []
        if got["builders"] == default and machines != "-":
            with open(machines) as f:
                lines = list(entries(f.read()))
        for line in lines:
            if line.startswith("@"):
                problems.append(f"the machines file reads another one, which the check can't follow: {line}")
        observed = [machine(line) for line in lines]
        # A key whose file the host doesn't name isn't compared.
        for o, b in zip(observed, e["builders"]):
            if b["keyFile"] is None:
                o["keyFile"] = None
        differ("the build machines", observed, [wanted(b) for b in e["builders"]])
    return problems


def main():
    nix, etc, expected_path = sys.argv[1:4]
    with open(expected_path) as f:
        expected = json.load(f)
    problems = check(nix, etc, expected)
    for p in problems:
        print(f"fleet.json: {expected['host']}'s Nix: {p}", file=sys.stderr)
    sys.exit(1 if problems else 0)


if __name__ == "__main__":
    main()
