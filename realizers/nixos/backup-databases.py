"""Databases in a restic backup: stage the declared SQLite databases, find live undeclared ones.

`stage` copies each declared SQLite database with sqlite-backup.py into a staging directory, at the
path the database has on the host, and removes copies of databases that are gone. A copy that fails
keeps the previous one, so the backup still takes a consistent, older copy.

`check` finds live databases the backup would read as plain files. A SQLite or DuckDB file that
changes while restic reads it lands torn in the snapshot. A database is live when a process holds
it open and it or its journal changed within the last day. The check takes the files processes
hold open, and keeps the databases among them that the backup would read, by restic's own exclude
rules; a database in a staged copy or an excluded path is declared. Undeclared ones are written as
exclude patterns, so the backup leaves them out instead of storing a torn copy, and counted in a
metric that alerts. A database nobody holds open, or that its holder hasn't written for a day,
reads whole: the fixtures that checkouts bring along, a browser's idle profile.
"""

import argparse
import json
import os
import re
import stat
import subprocess
import sys
import time

SQLITE = b"SQLite format 3\x00"
# A DuckDB file starts with an 8-byte checksum, then its magic bytes.
DUCKDB = b"DUCK"
# Files a database writes beside itself; a change to one is a change to the database.
COMPANIONS = ("-wal", "-journal", ".wal")
# SQLite's shared-memory index changes when readers read, so it only tells that the database is open.
SHARED = "-shm"


def component(part):
    """One path component of a restic pattern, Go's filepath.Match syntax, as a regular expression."""
    out, i = "", 0
    while i < len(part):
        c = part[i]
        if c == "*":
            out += "[^/]*"
        elif c == "?":
            out += "[^/]"
        elif c == "\\" and i + 1 < len(part):
            i += 1
            out += re.escape(part[i])
        elif c == "[":
            end = i + 1
            while end < len(part) and (part[end] != "]" or end == i + 1 or (end == i + 2 and part[i + 1] == "^")):
                end += 2 if part[end] == "\\" else 1
            if end >= len(part):
                raise ValueError(f"unterminated class in {part!r}")
            body = part[i + 1 : end]
            negate = body.startswith("^")
            body = body[1:] if negate else body
            # Members are characters, `\\` escaping any, and ranges lo-hi; a range running backwards
            # is empty, as in Go.
            members, j = [], 0

            def read(j):
                if body[j] == "\\" and j + 1 < len(body):
                    j += 1
                return body[j], j + 1

            while j < len(body):
                lo, j = read(j)
                if j + 1 < len(body) and body[j] == "-":
                    hi, j = read(j + 1)
                    if lo <= hi:
                        members.append(f"{re.escape(lo)}-{re.escape(hi)}")
                else:
                    members.append(re.escape(lo))
            # restic matches each component on its own, so a class never takes a separator.
            if members or negate:
                out += "(?!/)[" + ("^" if negate else "") + "".join(members) + ("/" if negate else "") + "]"
            else:
                out += "(?!)"
            i = end
        else:
            out += re.escape(c)
        i += 1
    return out


def pattern_regex(pattern):
    """A restic exclude pattern as a regular expression that matches a path the pattern's match
    ends at. A pattern matching anywhere in a path also ends at one of its ancestors, or at the
    path itself, which is how `Excludes.covers` checks it."""
    pattern = os.path.normpath(pattern)
    # An absolute pattern matches from the root, a relative one at any component.
    out = "^" if pattern.startswith("/") else ""
    for part in pattern.split("/"):
        if not part:
            continue
        # "**" stands for any number of components, none included.
        out += "(?:/[^/]+)*" if part == "**" else "/" + component(part)
    return out + "$"


class Excludes:
    def __init__(self, patterns):
        # restic lets a later `!pattern` take an exclusion back, even one this writes, so with one
        # it can't tell what the backup reads.
        reincludes = [p for p in patterns if p.startswith("!")]
        if reincludes:
            sys.exit(f"the backup takes exclusions back with {reincludes}; the check for live databases doesn't follow them")
        valid = []
        for p in patterns:
            try:
                valid.append(re.compile(pattern_regex(p)).pattern)
            except (ValueError, re.error) as e:
                # An empty range such as [z-a] matches nothing in restic either, and restic refuses
                # a malformed pattern before it reads anything.
                print(f"exclude pattern {p!r} matches nothing: {e}", file=sys.stderr)
        valid = [f"(?:{v})" for v in valid]
        self.regex = re.compile("|".join(valid) or "(?!)")

    def covers(self, path):
        """Whether restic leaves `path` out: a pattern matches it or a directory above it."""
        parts = os.path.normpath(path).split("/")
        return any(self.regex.search("/".join(parts[:i])) for i in range(2, len(parts) + 1))


def matching(pattern, recursive=True):
    """The existing paths an absolute pattern names, by the same rules as the exclusions: Go's
    filepath.Match within a component, `**` for any number of directories unless `recursive` is
    off, as in restic's --files-from."""
    paths = ["/"]
    for part in os.path.normpath(pattern).split("/"):
        if not part:
            continue
        found = []
        for path in paths:
            if part == "**" and recursive:
                found.append(path)
                for directory, dirs, _ in os.walk(path):
                    found.extend(os.path.join(directory, d) for d in dirs)
            elif not re.search(r"[*?\[\\]", part):
                if os.path.lexists(os.path.join(path, part)):
                    found.append(os.path.join(path, part))
            else:
                try:
                    rx = re.compile(component(part))
                    found.extend(e.path for e in os.scandir(path) if rx.fullmatch(e.name))
                except (OSError, ValueError, re.error):
                    pass
        paths = found
    return sorted(set(paths))


def read_patterns(path):
    """restic's exclude file format: one pattern per line, trimmed, '#' starts a comment line,
    `$NAME` expands from the environment and `$$` is a dollar sign."""
    patterns = []
    with open(path, encoding="utf-8", errors="surrogateescape") as f:
        for line in f:
            line = line.strip()
            if not line or line.startswith("#"):
                continue
            line = re.sub(
                r"\$(\$|[A-Za-z_][A-Za-z0-9_]*|\{[^}]*\})",
                lambda m: "$" if m.group(1) == "$" else os.environ.get(m.group(1).strip("{}"), ""),
                line,
            )
            patterns.append(line)
    return patterns


def literal(path):
    """A path as a restic pattern that matches only itself."""
    return re.sub(r"([*?\[\\])", r"\\\1", path).replace("$", "$$")


def database_kind(path):
    try:
        with open(path, "rb") as f:
            head = f.read(100)
    except OSError:
        return None, None
    if head.startswith(SQLITE):
        # Bytes 18 and 19 are the file format's write and read versions: 2 means WAL.
        return "sqlite", len(head) >= 20 and head[18] == 2 and head[19] == 2
    if head[8:12] == DUCKDB:
        return "duckdb", None
    return None, None


def open_files():
    """Paths of the files any process holds open."""
    paths = set()
    for pid in os.listdir("/proc"):
        if not pid.isdigit():
            continue
        try:
            fds = os.listdir(f"/proc/{pid}/fd")
        except OSError:
            continue
        for fd in fds:
            try:
                target = os.readlink(f"/proc/{pid}/fd/{fd}")
            except OSError:
                continue
            if target.startswith("/") and not target.endswith(" (deleted)"):
                paths.add(target)
    return paths


def inside(path, directories):
    return any(path == d or path.startswith(d.rstrip("/") + "/") for d in directories)


def scan(roots, excludes, staged, since):
    """Live databases the backup would read below `roots`: held open, by themselves or through a
    companion file, and changed since `since`."""
    databases = set()
    for path in open_files():
        for suffix in COMPANIONS + (SHARED,):
            if path.endswith(suffix):
                path = path[: -len(suffix)]
                break
        databases.add(path)
    found = []
    for path in sorted(databases):
        if not inside(path, roots) or inside(path, staged) or excludes.covers(path):
            continue
        try:
            st = os.lstat(path)
        except OSError:
            continue
        if not stat.S_ISREG(st.st_mode) or st.st_size < 512:
            continue
        written = st.st_mtime
        for suffix in COMPANIONS:
            try:
                written = max(written, os.lstat(path + suffix).st_mtime)
            except OSError:
                pass
        if written < since:
            continue
        kind, wal = database_kind(path)
        if kind is not None:
            found.append({"path": path, "kind": kind, "wal": wal, "bytes": st.st_size, "written": int(written)})
    return found


def expand(lines):
    """The targets restic reads from --files-from: each line trimmed, through Go's filepath.Glob."""
    roots = []
    for line in lines:
        line = line.strip()
        if line and not line.startswith("#"):
            roots.extend(matching(line, recursive=False))
    return roots


def stage(args):
    """Copies every database the patterns match to the same path below `args.into`. Prints and
    records the ones that failed, or that a literal path names and that don't exist."""
    root = os.path.normpath(args.into)
    os.makedirs(root, mode=0o700, exist_ok=True)
    os.chmod(root, 0o700)
    copies, failed = set(), []
    for pattern in args.databases:
        # Matched like the exclusions of the live files, so every database left out is staged.
        literal_path = not re.search(r"[*?\[]", pattern)
        matches = [os.path.normpath(pattern)] if literal_path else matching(pattern)
        for source in matches:
            copy = root + os.path.normpath(source)
            copies.add(copy)
            if not os.path.isfile(source):
                print(f"{source}: no such database; the backup keeps the previous copy, if any", file=sys.stderr)
                failed.append(source)
                continue
            os.makedirs(os.path.dirname(copy), mode=0o700, exist_ok=True)
            print(f"staging {source}", file=sys.stderr, flush=True)
            try:
                subprocess.run([sys.executable, "-I", args.copier, source, copy], check=True, timeout=args.timeout)
            except (subprocess.CalledProcessError, subprocess.TimeoutExpired) as e:
                print(f"{source}: not staged ({e}); the backup keeps the previous copy, if any", file=sys.stderr)
                failed.append(source)
    for directory, _, files in os.walk(root, topdown=False):
        for name in files:
            path = os.path.join(directory, name)
            if path not in copies:
                os.unlink(path)
        if directory != root and not os.listdir(directory):
            os.rmdir(directory)
    # Each dump runs now, so its result is this backup's; a dump that fails leaves the previous one.
    for unit in args.dump_unit:
        print(f"dumping with {unit}", file=sys.stderr, flush=True)
        if subprocess.run([args.systemctl, "start", unit]).returncode != 0:
            print(f"{unit} failed; the backup takes the previous dump, if any", file=sys.stderr)
            failed.append(unit)
    with open(args.record, "w", encoding="utf-8", errors="surrogateescape") as f:
        f.writelines(source + "\n" for source in failed)


def metric(name, help_text, label, value):
    return f"# HELP {name} {help_text}\n# TYPE {name} gauge\n{name}{label} {value}\n"


def check(args):
    started = time.time()
    with open(args.paths_from, encoding="utf-8", errors="surrogateescape") as f:
        roots = expand(f)
    excludes = Excludes([p for path in args.exclude_file for p in read_patterns(path)])
    staged = [os.path.normpath(s) for s in args.staged]
    found = scan(roots, excludes, staged, started - args.written_within)

    if args.report:
        for db in found:
            print(json.dumps(db))
        return

    for db in found:
        print(f"undeclared live {db['kind']} database, left out of this backup: {db['path']} ({db['bytes']} bytes)", file=sys.stderr)
    tmp = args.write_excludes + ".tmp"
    with open(tmp, "w", encoding="utf-8", errors="surrogateescape") as f:
        for db in found:
            for suffix in ("", "-wal", "-shm", "-journal", ".wal"):
                f.write(literal(db["path"] + suffix) + "\n")
    os.replace(tmp, args.write_excludes)
    unstaged = 0
    if args.unstaged and os.path.exists(args.unstaged):
        with open(args.unstaged, encoding="utf-8", errors="surrogateescape") as f:
            unstaged = sum(1 for line in f if line.strip())
    if args.metrics:
        label = f'{{backup="{args.job}"}}'
        tmp = args.metrics + ".tmp"
        with open(tmp, "w") as f:
            f.write(
                metric("restic_backup_undeclared_databases", "Live SQLite and DuckDB files the backup would read that no state declares; it leaves them out.", label, len(found))
                + metric("restic_backup_unstaged_databases", "Declared databases the backup couldn't copy or dump this time; it takes their previous copy, if any.", label, unstaged)
            )
        os.chmod(tmp, 0o644)
        os.replace(tmp, args.metrics)
    print(f"{len(found)} undeclared live databases, {unstaged} declared ones not copied or dumped ({time.time() - started:.1f} s)", file=sys.stderr)


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    commands = parser.add_subparsers(dest="command", required=True)

    p = commands.add_parser("stage", help="copy declared SQLite databases into the staging directory")
    p.add_argument("--into", required=True, help="the staging directory")
    p.add_argument("--copier", required=True, help="sqlite-backup.py")
    p.add_argument("--timeout", type=int, default=720, help="seconds one copy may take, stalls included")
    p.add_argument("--record", required=True, help="write the databases that weren't staged here")
    p.add_argument("--dump-unit", action="append", default=[], help="a unit that dumps a database the backup reads")
    p.add_argument("--systemctl", default="systemctl")
    p.add_argument("databases", nargs="*", help="paths or glob patterns of SQLite databases in WAL mode")
    p.set_defaults(run=stage)

    p = commands.add_parser("check", help="find live databases the backup would read as plain files")
    p.add_argument("--paths-from", required=True, help="the backup's --files-from list")
    p.add_argument("--exclude-file", action="append", default=[], help="the backup's exclude files")
    p.add_argument("--staged", action="append", default=[], help="directories the backup's preparation writes")
    p.add_argument("--written-within", type=int, default=86400, help="seconds since the last write of an open database that make it live")
    p.add_argument("--write-excludes", help="write undeclared databases here as exclude patterns")
    p.add_argument("--unstaged", help="the record `stage` wrote")
    p.add_argument("--metrics", help="Prometheus textfile to write")
    p.add_argument("--job", default="", help="the backup's name, the metrics' label")
    p.add_argument("--report", action="store_true", help="list the live databases as JSON and change nothing")
    p.set_defaults(run=check)

    args = parser.parse_args()
    if args.command == "check" and not args.report and not args.write_excludes:
        parser.error("check needs --write-excludes or --report")
    args.run(args)


if __name__ == "__main__":
    main()
