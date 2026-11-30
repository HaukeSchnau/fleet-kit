from contextlib import closing
import importlib.util
import json
import os
from pathlib import Path
import sqlite3
import subprocess
import sys
import tempfile
import time
import unittest

HERE = Path(__file__).parent
spec = importlib.util.spec_from_file_location("databases", HERE / "backup-databases.py")
module = importlib.util.module_from_spec(spec)
spec.loader.exec_module(module)
SCRIPT = [sys.executable, "-I", str(HERE / "backup-databases.py")]


def wal_database(path, rows=3):
    path.parent.mkdir(parents=True, exist_ok=True)
    db = sqlite3.connect(path)
    db.execute("PRAGMA journal_mode=WAL")
    db.execute("CREATE TABLE IF NOT EXISTS data (value)")
    db.executemany("INSERT INTO data VALUES (?)", [(i,) for i in range(rows)])
    db.commit()
    return db


class ExcludesMatchRestic(unittest.TestCase):
    """The check leaves out exactly what restic leaves out."""

    PATTERNS = [
        "/root/home/*/.cache",
        "/root/home/*/**/node_modules",
        "/root/home/*/.t3/userdata/*.sqlite*",
        "/root/var/lib/a?c",
        "/root/var/lib/[cd]ef",
        "/root/var/lib/g[a\\-c]h",
        "/root/var/lib/tree/**",
        "out",
    ]
    FILES = [
        "home/u/.cache/x",
        "home/u/keep/.cache/x",
        "home/u/node_modules/m",
        "home/u/a/b/node_modules/m",
        "home/u/a/b/kept",
        "home/u/.t3/userdata/state.sqlite",
        "home/u/.t3/userdata/state.sqlite-wal",
        "home/u/.t3/userdata/settings.json",
        "home/u/.t3/userdata/sub/state.sqlite",
        "var/lib/abc/f",
        "var/lib/abcd/f",
        "var/lib/def/f",
        "var/lib/eef/f",
        "var/lib/g-h/f",
        "var/lib/gbh/f",
        "var/lib/tree/deep/f",
        "var/lib/x/out/f",
        "var/lib/x/outs/f",
        "var/lib/out/inner/f",
    ]

    def restic_and_covers(self, base, tree, target, patterns):
        """The files below `target` that restic reads, and those that `Excludes.covers` keeps."""
        excludes = base / "excludes"
        excludes.write_text("\n".join(patterns) + "\n")
        env = {**os.environ, "RESTIC_REPOSITORY": str(base / "repo"), "RESTIC_PASSWORD": "test", "RESTIC_CACHE_DIR": str(base / "cache")}
        if not (base / "repo").exists():
            subprocess.run(["restic", "init", "--quiet"], env=env, check=True)
        out = subprocess.run(
            ["restic", "backup", "--dry-run", "--json", "-vv", "--exclude-file", str(excludes), str(target)],
            env=env, check=True, capture_output=True, text=True,
        ).stdout
        by_restic = set()
        for line in out.splitlines():
            message = json.loads(line)
            if message.get("message_type") == "verbose_status" and message["item"] and not message["item"].endswith("/"):
                by_restic.add(message["item"])
        covers = module.Excludes(module.read_patterns(excludes)).covers
        kept = {str(tree / name) for name in self.FILES if (tree / name).is_relative_to(target) and not covers(str(tree / name))}
        return kept, by_restic

    def test_against_restic_dry_run(self):
        with tempfile.TemporaryDirectory() as directory:
            base = Path(directory)
            tree = base / "root"
            for name in self.FILES:
                (tree / name).parent.mkdir(parents=True, exist_ok=True)
                (tree / name).write_text(name)
            # The patterns name absolute paths below the temporary directory.
            patterns = [p.replace("/root/", f"{tree}/", 1) if p.startswith("/root/") else p for p in self.PATTERNS]
            kept, by_restic = self.restic_and_covers(base, tree, tree, patterns)
            self.assertEqual(kept, by_restic)
            self.assertIn(str(tree / "home/u/a/b/kept"), kept)
            self.assertNotIn(str(tree / "var/lib/x/out/f"), kept)
            # A relative pattern that matches a component above the target leaves the target out.
            kept, by_restic = self.restic_and_covers(base, tree, tree / "var/lib/out/inner", patterns)
            self.assertEqual(kept, by_restic)
            self.assertEqual(kept, set())

    def test_go_pattern_syntax(self):
        excludes = module.Excludes(["/a/[bc]?/x\\*y", "/n/[^q]", "/bad/[z"])
        self.assertTrue(excludes.covers("/a/b1/x*y/f"))
        self.assertFalse(excludes.covers("/a/b1/xzy"))
        self.assertFalse(excludes.covers("/a/d1/x*y"))
        self.assertTrue(excludes.covers("/n/r"))
        self.assertFalse(excludes.covers("/n/q"))
        self.assertEqual(module.literal("/p/a[1]*$x"), "/p/a\\[1]\\*$$x")


class Stage(unittest.TestCase):
    def test_copies_below_the_staging_directory_and_prunes(self):
        with tempfile.TemporaryDirectory() as directory:
            base = Path(directory)
            staging = base / "staging"
            stale = staging / "gone.db"
            stale.parent.mkdir(parents=True)
            stale.write_text("an earlier copy of a database that is gone")
            with closing(wal_database(base / "live/a/one_1.sqlite")), closing(wal_database(base / "live/b/one_2.sqlite", rows=5)):
                rollback = sqlite3.connect(base / "live/rollback.db")
                rollback.execute("CREATE TABLE data (value)")
                rollback.commit()
                rollback.close()
                record = base / "unstaged"
                subprocess.run(
                    SCRIPT + ["stage", "--into", str(staging), "--copier", str(HERE / "sqlite-backup.py"), "--record", str(record),
                              str(base / "live/*/one_*.sqlite"), str(base / "live/rollback.db"), str(base / "live/missing.db")],
                    check=True,
                )
            for name, rows in (("live/a/one_1.sqlite", 3), ("live/b/one_2.sqlite", 5)):
                copy = Path(str(staging) + str(base / name))
                with closing(sqlite3.connect(copy)) as db:
                    self.assertEqual(db.execute("PRAGMA integrity_check").fetchone(), ("ok",))
                    self.assertEqual(db.execute("SELECT count(*) FROM data").fetchone(), (rows,))
            self.assertFalse(stale.exists())
            self.assertEqual(record.read_text().split(), [str(base / "live/rollback.db"), str(base / "live/missing.db")])
            self.assertEqual(staging.stat().st_mode & 0o777, 0o700)

    def test_patterns_match_like_restic_and_missing_databases_keep_their_copies(self):
        with tempfile.TemporaryDirectory() as directory:
            base = Path(directory)
            staging = base / "staging"
            nested = base / "live/a/.b/c/db.sqlite"
            gone = base / "live/gone.sqlite"
            with closing(wal_database(nested)), closing(wal_database(gone)):
                args = SCRIPT + ["stage", "--into", str(staging), "--copier", str(HERE / "sqlite-backup.py"), "--record", str(base / "unstaged")]
                subprocess.run(args + [str(base / "live/**/db.sqlite"), str(gone)], check=True)
            gone.unlink()
            subprocess.run(args + [str(base / "live/**/db.sqlite"), str(gone)], check=True)
            self.assertTrue(Path(str(staging) + str(nested)).exists())
            self.assertTrue(Path(str(staging) + str(gone)).exists())
            self.assertEqual((base / "unstaged").read_text().split(), [str(gone)])

    def test_bracket_classes_match_like_restic(self):
        with tempfile.TemporaryDirectory() as directory:
            base = Path(directory)
            pattern = str(base / "live/db-[^0].sqlite")
            for n in (0, 1):
                wal_database(base / f"live/db-{n}.sqlite").close()
            subprocess.run(
                SCRIPT + ["stage", "--into", str(base / "staging"), "--copier", str(HERE / "sqlite-backup.py"), "--record", str(base / "unstaged"), pattern],
                check=True,
            )
            staged = {p.name for p in (Path(str(base / "staging") + str(base / "live"))).iterdir()}
            excluded = {f"db-{n}.sqlite" for n in (0, 1) if module.Excludes([pattern]).covers(str(base / f"live/db-{n}.sqlite"))}
            self.assertEqual(staged, excluded)
            self.assertEqual(staged, {"db-1.sqlite"})

    def test_classes_stay_within_a_component_and_empty_ranges_match_nothing(self):
        excludes = module.Excludes(["/live/a[^x]b", "/live/[z-a]", "/live/ok", "/live/r[z-aa]"])
        self.assertTrue(excludes.covers("/live/ra"))
        self.assertFalse(excludes.covers("/live/rb"))
        self.assertFalse(excludes.covers("/live/a/b"))
        self.assertTrue(excludes.covers("/live/ayb"))
        self.assertFalse(excludes.covers("/live/z"))
        self.assertTrue(excludes.covers("/live/ok"))

    def test_files_from_lines_are_trimmed_and_globbed_like_restic(self):
        with tempfile.TemporaryDirectory() as directory:
            base = Path(directory)
            (base / "a*b").mkdir()
            (base / "axb").mkdir()
            roots = module.expand([f"  {base}/a\\*b  \n", f"{base}/**\n", "# comment\n", "\n"])
            self.assertEqual(roots, [str(base / "a*b"), str(base / "a*b"), str(base / "axb")])

    def test_escaped_characters_in_a_class_are_themselves(self):
        excludes = module.Excludes(["/live/db[a\\-c].sqlite"])
        self.assertTrue(excludes.covers("/live/db-.sqlite"))
        self.assertFalse(excludes.covers("/live/dbb.sqlite"))

    def test_runs_the_dumps_and_records_the_ones_that_failed(self):
        with tempfile.TemporaryDirectory() as directory:
            base = Path(directory)
            systemctl = base / "systemctl"
            systemctl.write_text('#!/bin/sh\necho "$@" >> "$(dirname "$0")/started"\n[ "$2" != failed.service ]\n')
            systemctl.chmod(0o755)
            subprocess.run(
                SCRIPT + ["stage", "--into", str(base / "staging"), "--copier", str(HERE / "sqlite-backup.py"), "--record", str(base / "unstaged"),
                          "--systemctl", str(systemctl), "--dump-unit", "kept.service", "--dump-unit", "failed.service"],
                check=True,
            )
            self.assertEqual((base / "started").read_text().splitlines(), ["start kept.service", "start failed.service"])
            self.assertEqual((base / "unstaged").read_text().split(), ["failed.service"])

    def test_a_failed_copy_keeps_the_previous_one(self):
        with tempfile.TemporaryDirectory() as directory:
            base = Path(directory)
            staging = base / "staging"
            source = base / "live/db.sqlite"
            with closing(wal_database(source)):
                args = SCRIPT + ["stage", "--into", str(staging), "--copier", str(HERE / "sqlite-backup.py"), "--record", str(base / "unstaged"), str(source)]
                subprocess.run(args, check=True)
            copy = Path(str(staging) + str(source))
            before = copy.read_bytes()
            # Rollback journal mode: the copier refuses it.
            with closing(sqlite3.connect(source)) as db:
                db.execute("PRAGMA journal_mode=DELETE")
            subprocess.run(args, check=True)
            self.assertEqual(copy.read_bytes(), before)
            self.assertEqual((base / "unstaged").read_text().split(), [str(source)])


class Check(unittest.TestCase):
    def run_check(self, base, roots, excludes=(), staged=(), extra=()):
        (base / "includes").write_text("\n".join(str(r) for r in roots) + "\n")
        (base / "excludes").write_text("\n".join(excludes) + "\n")
        (base / "unstaged").write_text("/somewhere/else.db\n")
        args = SCRIPT + ["check", "--paths-from", str(base / "includes"), "--exclude-file", str(base / "excludes"),
                         "--write-excludes", str(base / "undeclared"), "--unstaged", str(base / "unstaged"),
                         "--metrics", str(base / "metrics.prom"), "--job", "host"]
        for s in staged:
            args += ["--staged", str(s)]
        args += list(extra)
        subprocess.run(args, check=True)
        return (base / "undeclared").read_text().splitlines(), (base / "metrics.prom").read_text()

    def test_leaves_out_open_databases_written_today_that_nothing_declares(self):
        with tempfile.TemporaryDirectory() as directory:
            base = Path(directory)
            tree = base / "tree"
            live = tree / "app/live [1].db"
            excluded = tree / "cache/live.db"
            staged = tree / "staged/live.db"
            idle = tree / "app/idle.db"
            closed = tree / "app/closed.db"
            wal_database(closed).close()
            with closing(wal_database(live)), closing(wal_database(excluded)), closing(wal_database(staged)), closing(wal_database(idle)):
                old = time.time() - 3 * 86400
                for name in (idle, Path(f"{idle}-wal")):
                    os.utime(name, (old, old))
                (tree / "app/notes.txt").write_text("not a database")
                undeclared, metrics = self.run_check(base, [tree], excludes=[f"{tree}/cache"], staged=[tree / "staged"])
            self.assertEqual(undeclared[0], str(tree / "app/live \\[1].db"))
            self.assertEqual(len(undeclared), 5)
            self.assertIn('restic_backup_undeclared_databases{backup="host"} 1\n', metrics)
            self.assertIn('restic_backup_unstaged_databases{backup="host"} 1\n', metrics)

    def test_refuses_exclusions_taken_back(self):
        with tempfile.TemporaryDirectory() as directory:
            base = Path(directory)
            with self.assertRaises(subprocess.CalledProcessError):
                self.run_check(base, [base], excludes=[f"{base}/cache", f"!{base}/cache/live.db"])

    def test_finds_a_database_whose_wal_alone_changed(self):
        with tempfile.TemporaryDirectory() as directory:
            base = Path(directory)
            path = base / "tree/db.sqlite"
            with closing(wal_database(path)) as db:
                old = time.time() - 3 * 86400
                os.utime(path, (old, old))
                db.execute("INSERT INTO data VALUES (99)")
                db.commit()
                undeclared, _ = self.run_check(base, [base / "tree"])
            self.assertEqual(undeclared[0], str(path))


if __name__ == "__main__":
    unittest.main()
