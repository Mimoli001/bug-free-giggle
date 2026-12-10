#!/usr/bin/env python3
"""Restrict Mrouter to an allowlist of providers (default: qoder,opencode).

Mrouter is seeded from the 9router data dir on first boot, which carries every
provider connection and custom model from that install. This fork must only
expose the allowlisted providers' models, so on every boot (idempotent, also
re-applied to restored snapshots) this script, operating only on Mrouter's own
database:

- deactivates every providerConnection whose provider is not allowlisted
  (opencode free needs no connection row; it is served dynamically),
- deletes customModels kv entries and disabledModels rows for other aliases,
- deletes combos referencing non-allowlisted model prefixes,
- prunes per-provider strategy/thinking settings for other providers.

Usage: mrouter-restrict.py <data.sqlite> [provider,provider,...]
Prints only counts (never credentials). Diagnostics on stderr.
"""
import json
import os
import sqlite3
import sys
import urllib.request

DEFAULT_ALLOWED = ("qoder", "opencode")
# Model-id prefixes / uiAliases that belong to the allowlisted providers.
ALLOWED_ALIASES = {"qoder", "qd", "opencode", "oc"}


def model_prefix(model):
    text = str(model or "")
    return text.split("/")[0].strip().lower() if "/" in text else text.strip().lower()


def main() -> int:
    if len(sys.argv) not in (2, 3):
        return 2
    db_path = sys.argv[1]
    allowed = tuple(p.strip() for p in (sys.argv[2] if len(sys.argv) == 3 else ",".join(DEFAULT_ALLOWED)).split(",") if p.strip())
    if not allowed:
        allowed = DEFAULT_ALLOWED
    if not os.path.isfile(db_path):
        print("mrouter-restrict: database not created yet", file=sys.stderr)
        return 0

    uri = "file:" + urllib.request.pathname2url(db_path) + "?mode=rw"
    con = sqlite3.connect(uri, uri=True, timeout=10, isolation_level=None)
    try:
        con.execute("pragma busy_timeout=10000")
        con.execute("BEGIN IMMEDIATE")
        try:
            summary = {}

            tables = {r[0] for r in con.execute("select name from sqlite_master where type='table'")}
            if "providerConnections" in tables:
                placeholders = ",".join("?" for _ in allowed)
                cur = con.execute(
                    f"update providerConnections set isActive=0 where provider not in ({placeholders}) and isActive<>0",
                    allowed,
                )
                summary["connections_deactivated"] = cur.rowcount

            if "kv" in tables:
                removed_custom = 0
                rows = con.execute("select key from kv where scope='customModels'").fetchall()
                for (key,) in rows:
                    alias = str(key).split("|")[0].strip().lower() if key else ""
                    if alias not in ALLOWED_ALIASES:
                        con.execute("delete from kv where scope='customModels' and key=?", (key,))
                        removed_custom += 1
                summary["custom_models_removed"] = removed_custom

                removed_disabled = 0
                allowed_ids = {a.lower() for a in allowed} | ALLOWED_ALIASES
                rows = con.execute("select key from kv where scope='disabledModels'").fetchall()
                for (key,) in rows:
                    if str(key).strip().lower() not in allowed_ids:
                        con.execute("delete from kv where scope='disabledModels' and key=?", (key,))
                        removed_disabled += 1
                summary["disabled_models_cleared"] = removed_disabled

            if "combos" in tables:
                removed_combos = 0
                for combo_id, models in con.execute("select id, models from combos").fetchall():
                    try:
                        parsed = json.loads(models) if isinstance(models, str) else models
                    except Exception:
                        parsed = None
                    entries = parsed if isinstance(parsed, list) else []
                    def entry_prefix(entry):
                        text = entry if isinstance(entry, str) else (entry.get("model") or entry.get("id") or "") if isinstance(entry, dict) else ""
                        return model_prefix(text)
                    if not entries or any(entry_prefix(e) not in ALLOWED_ALIASES for e in entries):
                        con.execute("delete from combos where id=?", (combo_id,))
                        removed_combos += 1
                summary["combos_removed"] = removed_combos

            if "settings" in tables:
                row = con.execute("select data from settings where id=1").fetchone()
                if row:
                    data = json.loads(row[0])
                    changed = False
                    for field in ("providerStrategies", "providerThinking"):
                        values = data.get(field)
                        if isinstance(values, dict):
                            kept = {k: v for k, v in values.items() if str(k).strip().lower() in {a.lower() for a in allowed}}
                            if kept != values:
                                data[field] = kept
                                changed = True
                    if changed:
                        con.execute("update settings set data=? where id=1", (json.dumps(data),))
                        summary["settings_pruned"] = 1

            con.execute("COMMIT")
            print("mrouter-restrict: allowed=%s %s" % (",".join(allowed), summary))
            return 0
        except Exception:
            try:
                con.execute("ROLLBACK")
            except Exception:
                pass
            raise
    except Exception as error:
        print(f"mrouter-restrict: {type(error).__name__}: {error}", file=sys.stderr)
        return 0
    finally:
        con.close()


if __name__ == "__main__":
    sys.exit(main())
