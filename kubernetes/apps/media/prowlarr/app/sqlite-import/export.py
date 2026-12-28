"""Step 3: turn a copy of prowlarr.db into one SQL transaction. /config is mounted read-only.

Output and errors name tables and counts only, never values: the rows hold credentials.
"""
import os
import shutil
import sqlite3
import sys

SRC = "/config/prowlarr.db"
COPY = "/work/prowlarr.db"
OUT = "/work/load.sql"

CHECK_COLUMNS = """
DO $$
DECLARE bad text;
BEGIN
  SELECT string_agg(coalesce(s.t, p.t) || '.' || coalesce(s.c, p.c), ', ') INTO bad
  FROM src_cols s FULL JOIN (
    SELECT table_name::text AS t, column_name::text AS c
    FROM information_schema.columns WHERE table_schema = 'public'
  ) p ON p.t = s.t AND p.c = s.c
  WHERE s.t IS NULL OR p.t IS NULL;
  IF bad IS NOT NULL THEN RAISE EXCEPTION 'STOP: columns differ: %', bad; END IF;
END $$;
"""

CHECK_VERSION = """
DO $$
DECLARE pg bigint;
BEGIN
  SELECT max("Version") INTO pg FROM "VersionInfo";
  IF pg IS DISTINCT FROM {version} THEN
    RAISE EXCEPTION 'STOP: schema version is {version} in SQLite and % in Postgres', pg;
  END IF;
END $$;
"""

FINISH = """
DO $$
DECLARE r record; n bigint; top bigint;
BEGIN
  FOR r IN SELECT t, rows FROM src_counts LOOP
    EXECUTE format('SELECT count(*), max("Id") FROM %I', r.t) INTO n, top;
    IF n <> r.rows THEN
      RAISE EXCEPTION 'STOP: % has % rows, SQLite has %', r.t, n, r.rows;
    END IF;
    PERFORM setval(pg_get_serial_sequence(quote_ident(r.t), 'Id'), coalesce(top, 1), top IS NOT NULL);
  END LOOP;
END $$;
CREATE SCHEMA IF NOT EXISTS homelab;
CREATE TABLE IF NOT EXISTS homelab.sqlite_import (id text PRIMARY KEY, imported_at timestamptz NOT NULL);
INSERT INTO homelab.sqlite_import VALUES (:'import_id', clock_timestamp());
COMMIT;
"""


def field(value):
    if value is None:
        return r"\N"
    if isinstance(value, bytes):
        raise ValueError("binary value")
    text = str(value)
    if "\0" in text:
        raise ValueError("NUL character")
    return text.replace("\\", "\\\\").replace("\t", "\\t").replace("\n", "\\n").replace("\r", "\\r")


def quote(name):
    return '"' + name.replace('"', '""') + '"'


def copy_block(out, target, columns, rows):
    out.write(f"COPY {target} ({', '.join(map(quote, columns))}) FROM stdin;\n")
    count = 0
    for row in rows:
        out.write("\t".join(map(field, row)) + "\n")
        count += 1
    out.write("\\.\n")
    return count


def main():
    with open("/work/state") as f:
        if f.read().strip() != "import":
            return
    if not os.path.isfile(SRC):
        sys.exit("STOP: there is no prowlarr.db")
    shutil.copyfile(SRC, COPY)
    if os.path.exists(SRC + "-wal"):
        shutil.copyfile(SRC + "-wal", COPY + "-wal")

    db = sqlite3.connect(COPY)
    if db.execute("PRAGMA integrity_check").fetchone()[0] != "ok":
        sys.exit("STOP: integrity_check failed on the SQLite copy")
    if db.execute('SELECT count(*) FROM "Indexers"').fetchone()[0] == 0:
        sys.exit("STOP: the SQLite database has no indexers")

    tables = [r[0] for r in db.execute(
        "SELECT name FROM sqlite_master WHERE type = 'table' AND name NOT LIKE 'sqlite\\_%' ESCAPE '\\' ORDER BY name")]
    columns = {t: [r[1] for r in db.execute(f"PRAGMA table_info({quote(t)})")] for t in tables}
    version = db.execute('SELECT max("Version") FROM "VersionInfo"').fetchone()[0]
    data = [t for t in tables if t != "VersionInfo"]

    os.umask(0o077)
    with open(OUT, "w", encoding="utf-8", newline="\n") as out:
        out.write("BEGIN;\nSET LOCAL TIME ZONE 'UTC';\n")
        out.write("CREATE TEMP TABLE src_cols (t text, c text) ON COMMIT DROP;\n")
        out.write("CREATE TEMP TABLE src_counts (t text, rows bigint) ON COMMIT DROP;\n")
        copy_block(out, "src_cols", ["t", "c"], ((t, c) for t in tables for c in columns[t]))
        out.write(CHECK_COLUMNS)
        out.write(CHECK_VERSION.format(version=int(version)))
        out.write(f"TRUNCATE {', '.join(map(quote, data))};\n")
        counts = []
        for t in data:
            try:
                rows = db.execute(f"SELECT {', '.join(map(quote, columns[t]))} FROM {quote(t)}")
                counts.append((t, copy_block(out, quote(t), columns[t], rows)))
            except (ValueError, sqlite3.Error) as e:
                sys.exit(f"STOP: cannot export {t}: {type(e).__name__}")
            print(f"{t}: {counts[-1][1]} rows")
        copy_block(out, "src_counts", ["t", "rows"], counts)
        out.write(FINISH)
    db.close()


try:
    main()
finally:
    for suffix in ("", "-wal", "-shm"):
        if os.path.exists(COPY + suffix):
            os.remove(COPY + suffix)
