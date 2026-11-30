from contextlib import closing
import importlib.util
from pathlib import Path
import sqlite3
import tempfile
import unittest
from unittest.mock import patch

spec = importlib.util.spec_from_file_location(
    "backup", Path(__file__).with_name("sqlite-backup.py")
)
module = importlib.util.module_from_spec(spec)
spec.loader.exec_module(module)


class SnapshotTest(unittest.TestCase):
    def test_writers_commit_while_backup_keeps_original_snapshot(self):
        with tempfile.TemporaryDirectory() as directory:
            source, destination = Path(directory) / "source", Path(directory) / "copy"
            with closing(sqlite3.connect(source)) as writer:
                writer.execute("PRAGMA journal_mode=WAL")
                writer.execute(
                    "CREATE TABLE data (id INTEGER PRIMARY KEY, generation INTEGER, payload BLOB)"
                )
                writer.executemany(
                    "INSERT INTO data VALUES (?,0,zeroblob(4096))", [(i,) for i in range(2048)]
                )
                writer.commit()
                writes = []

                def concurrent_write(phase, **fields):
                    if phase in ("sqlite-snapshot-open", "sqlite-copy"):
                        writer.execute("UPDATE data SET generation=generation+1")
                        writer.commit()
                        writes.append(phase)

                with patch.object(module, "emit", side_effect=concurrent_write):
                    module.backup(source, destination)
                self.assertGreaterEqual(len(writes), 3)
                self.assertFalse(Path(str(destination) + "-wal").exists())
                with closing(sqlite3.connect(destination)) as restored:
                    self.assertEqual(restored.execute("PRAGMA integrity_check").fetchone(), ("ok",))
                    self.assertEqual(
                        restored.execute(
                            "SELECT count(*),min(generation),max(generation) FROM data"
                        ).fetchone(),
                        (2048, 0, 0),
                    )
                self.assertGreater(
                    writer.execute("SELECT min(generation) FROM data").fetchone()[0], 0
                )
                self.assertEqual(destination.stat().st_mode & 0o777, 0o600)

    def test_deadline_preserves_previous_copy_and_releases_reader(self):
        with tempfile.TemporaryDirectory() as directory:
            source, destination = Path(directory) / "source", Path(directory) / "copy"
            with closing(sqlite3.connect(source)) as writer:
                writer.execute("PRAGMA journal_mode=WAL")
                writer.execute("CREATE TABLE data (value)")
                writer.commit()
                destination.write_bytes(b"previous accepted copy")
                with self.assertRaises(TimeoutError):
                    module.backup(source, destination, deadline_seconds=0)
                self.assertEqual(destination.read_bytes(), b"previous accepted copy")
                self.assertEqual(list(Path(directory).glob(".sqlite-backup-*")), [])
                self.assertEqual(writer.execute("PRAGMA wal_checkpoint(TRUNCATE)").fetchone()[0], 0)

    def test_non_wal_source_is_refused(self):
        with tempfile.TemporaryDirectory() as directory:
            source, destination = Path(directory) / "source", Path(directory) / "copy"
            with closing(sqlite3.connect(source)) as writer:
                writer.execute("CREATE TABLE data (value)")
            with self.assertRaisesRegex(RuntimeError, "WAL"):
                module.backup(source, destination)
            self.assertFalse(destination.exists())


if __name__ == "__main__":
    unittest.main()
