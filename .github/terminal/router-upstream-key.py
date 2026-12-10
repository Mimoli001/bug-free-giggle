#!/usr/bin/env python3
"""Return (creating if needed) the dedicated 9router API key for the public gateway.

9router >= 0.5.128 requires a valid 9router API key for proxied /v1/* requests. The public
gateway authenticates callers with TTYD_PASS and then presents this key upstream, so the key
lives only in 9router's own database (inside the encrypted state snapshot) and is never
committed to this repository or printed by boot logs.

Usage: router-upstream-key.py <data.sqlite> [machine-id-file]
Prints the key on stdout, or nothing when the database/schema is not usable yet. Idempotent:
an existing active key named "gateway-public" (or $ROUTER_UPSTREAM_KEY_NAME) is reused as-is. The database is opened read-write
without creating it, and select+insert run under BEGIN IMMEDIATE so concurrent callers cannot
both create a key. Diagnostics on stderr never contain the key.
"""
import os
import secrets
import sqlite3
import sys
import urllib.request
import uuid
from datetime import datetime, timezone

KEY_NAME = os.environ.get("ROUTER_UPSTREAM_KEY_NAME") or "gateway-public"
REQUIRED_COLUMNS = {"id", "key", "name", "machineId", "isActive", "createdAt", "accessRestricted", "accessAllow"}


def main() -> int:
    if len(sys.argv) not in (2, 3):
        return 2
    db_path = sys.argv[1]
    machine_id = "gateway"
    if len(sys.argv) == 3:
        try:
            with open(sys.argv[2], encoding="utf-8") as fh:
                machine_id = fh.read().strip() or machine_id
        except OSError:
            pass
    if not os.path.isfile(db_path):
        print("router-upstream-key: database not created yet", file=sys.stderr)
        return 0
    con = None
    try:
        uri = "file:" + urllib.request.pathname2url(db_path) + "?mode=rw"
        con = sqlite3.connect(uri, uri=True, timeout=10, isolation_level=None)
        con.execute("pragma busy_timeout=10000")
        columns = {row[1] for row in con.execute("pragma table_info(apiKeys)")}
        if not REQUIRED_COLUMNS.issubset(columns):
            print("router-upstream-key: apiKeys schema not ready", file=sys.stderr)
            return 0
        con.execute("BEGIN IMMEDIATE")
        try:
            row = con.execute(
                "select key from apiKeys where name=? and isActive=1 and key<>'' order by createdAt limit 1",
                (KEY_NAME,),
            ).fetchone()
            if row and row[0]:
                con.execute("COMMIT")
                print(row[0])
                return 0
            key = "sk-" + secrets.token_hex(16)
            created_at = datetime.now(timezone.utc).isoformat().replace("+00:00", "Z")
            con.execute(
                "insert into apiKeys(id,key,name,machineId,isActive,createdAt,accessRestricted,accessAllow)"
                " values(?,?,?,?,1,?,0,'[]')",
                (str(uuid.uuid4()), key, KEY_NAME, machine_id, created_at),
            )
            con.execute("COMMIT")
            print(key)
            return 0
        except Exception:
            try:
                con.execute("ROLLBACK")
            except Exception:
                pass
            raise
    except Exception as error:
        print(f"router-upstream-key: {type(error).__name__}: {error}", file=sys.stderr)
        return 0
    finally:
        if con is not None:
            con.close()


if __name__ == "__main__":
    sys.exit(main())
