"""Copies a SQLite database in WAL mode from one read snapshot, so writers keep committing
while it copies. A copy that fails or runs past its deadline leaves the previous one in place."""

import argparse
from contextlib import closing
import json
import os
from pathlib import Path
import sqlite3
import tempfile
import time


def emit(phase, **fields):
    print(json.dumps({"phase": phase, **fields}), flush=True)


def backup(source: Path, destination: Path, deadline_seconds: float = 600):
    started = time.monotonic()
    deadline = started + deadline_seconds
    last_report = started - 10
    fd, name = tempfile.mkstemp(prefix=".sqlite-backup-", dir=destination.parent)
    os.close(fd)
    partial = Path(name)
    try:
        with closing(
            sqlite3.connect(source.resolve().as_uri() + "?mode=ro", uri=True, timeout=1)
        ) as src:
            if src.execute("PRAGMA journal_mode").fetchone()[0] != "wal":
                raise RuntimeError(
                    "Online snapshot requires WAL mode; refusing to block application writers"
                )
            src.execute("BEGIN")
            # Establish one snapshot before copying. Without this transaction,
            # writes from other connections can restart the incremental copy.
            src.execute("SELECT count(*) FROM sqlite_schema").fetchone()
            emit("sqlite-snapshot-open")

            def progress(status, remaining, total):
                nonlocal last_report
                now = time.monotonic()
                if now >= deadline:
                    raise TimeoutError("SQLite snapshot copy exceeded its deadline")
                if now - last_report >= 10 or remaining == 0:
                    emit(
                        "sqlite-copy",
                        remaining_pages=remaining,
                        total_pages=total,
                        elapsed_seconds=round(now - started, 2),
                        status=status,
                    )
                    last_report = now

            with closing(sqlite3.connect(partial)) as dst:
                src.backup(dst, pages=256, progress=progress, sleep=0.05)
            src.rollback()
        # Closing the destination flushes its journal. Publish only a complete
        # database; the existing staged copy survives a failed attempt.
        os.replace(partial, destination)
        emit(
            "sqlite-copy-complete",
            bytes=destination.stat().st_size,
            elapsed_seconds=round(time.monotonic() - started, 2),
        )
    finally:
        partial.unlink(missing_ok=True)
        Path(str(partial) + "-journal").unlink(missing_ok=True)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("source", type=Path)
    parser.add_argument("destination", type=Path)
    parser.add_argument("--deadline-seconds", type=float, default=600)
    args = parser.parse_args()
    backup(args.source, args.destination, args.deadline_seconds)
