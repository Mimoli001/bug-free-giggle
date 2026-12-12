#!/usr/bin/env bash
# End-to-end regression harness for the Telegram mirror glue in terminal.sh (save + dual-source
# restore), using the stubbed gh in fake_gh/ and the in-memory fake Telethon in fake_telethon/.
# No network and no real Telegram/GitHub access. Run: bash .github/terminal/tests/e2e-telegram.sh
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/../../.." && pwd)"
T="$ROOT/.github/terminal/terminal.sh"
E="$(mktemp -d /tmp/tg-e2e.XXXXXX)"
cleanup() { rm -rf "$E" 2>/dev/null || sudo rm -rf "$E" 2>/dev/null || true; }
trap cleanup EXIT

mkdir -p "$E/bin" "$E/state/workspaces" "$E/runner" "$E/registry"
cp "$HERE/fake_gh/gh" "$E/bin/gh"; chmod +x "$E/bin/gh"
export PATH="$E/bin:$PATH"
export GH_STUB_REGISTRY="$E/registry"
export STATE_DIR="$E/state"
export RUNNER_TEMP="$E/runner"
export GITHUB_REPOSITORY="owner/bug-free-giggle"
export STATE_PASSPHRASE="test-pass-123"
export PYTHONPATH="$HERE/fake_telethon"
export FAKE_TG_STATE="$E/tg-state.json"
export TG_API_ID="123456"
export TG_API_HASH="ffffffffffffffffffffffffffffffff"
export TG_SESSION_STRING="fake-session-string"

fail() { echo "E2E FAIL: $*" >&2; exit 1; }
assert_contains() { grep -q -- "$2" "$1" || fail "expected '$2' in $1"; }
assert_not_contains() { ! grep -q -- "$2" "$1" || fail "did not expect '$2' in $1"; }
assert_content() { [ "$(cat "$STATE_DIR/workspaces/hello.txt")" = "$2" ] || fail "content: got '$(cat "$STATE_DIR/workspaces/hello.txt")' want '$2'"; }

run_save() { bash "$T" save >"$E/last.log" 2>&1 || { cat "$E/last.log"; fail "save rc!=0"; }; }
run_restore() { bash "$T" restore >"$E/last.log" 2>&1 || { cat "$E/last.log"; fail "restore rc!=0"; }; }
wipe_state() { rm -rf "$E/state"; mkdir -p "$E/state"; }

printf 'version-1\n' > "$STATE_DIR/workspaces/hello.txt"
touch "$STATE_DIR.restored"

# 1. Dual save: GitHub (unchanged path) + Telegram mirror in the same save.
run_save
assert_contains "$E/last.log" "SAVE SUCCESS"
assert_contains "$E/last.log" "Telegram mirror: checkpoint"
ls "$E"/registry/state-*.done >/dev/null || fail "no GitHub .done asset"
python3 - "$FAKE_TG_STATE" <<'PY' || fail "telegram state assertions"
import json, sys
d = json.load(open(sys.argv[1]))
assert len(d["channels"]) == 1, d["channels"]
ch = d["channels"][0]
assert ch["username"] is None, "channel must be private (no username)"
assert ch["pinned_msg_id"] is not None, "INDEX must be pinned"
names = [m["filename"] for m in d["messages"] if m["filename"]]
assert any(n.endswith(".enc.000") for n in names), names
assert any(n.endswith(".done") for n in names), names
assert any(n.endswith(".json") for n in names), names
PY

# 2. Second checkpoint: same single channel reused, second group added.
TS1=$(ls "$E"/registry/state-*.done | head -1); TS1=${TS1##*state-}; TS1=${TS1%.done}
printf 'version-2\n' > "$STATE_DIR/workspaces/hello.txt"
run_save
assert_contains "$E/last.log" "reusing existing private managed channel"
TS2=$(ls "$E"/registry/state-*.done | sort | tail -1); TS2=${TS2##*state-}; TS2=${TS2%.done}
[ "$TS1" != "$TS2" ] || fail "second save did not produce a new stamp"
python3 -c "import json,sys; d=json.load(open(sys.argv[1])); assert len(d['channels'])==1" "$FAKE_TG_STATE" \
  || fail "channel duplicated on second save"

# 2b. A failed mirror does not lose the checkpoint: the next save backfills it (oldest first)
#     alongside the new one, instead of superseding it.
printf 'version-2b\n' > "$STATE_DIR/workspaces/hello.txt"
FAKE_TG_FAIL_SEND_FILE_TIMES=99 bash "$T" save >"$E/last.log" 2>&1 \
  || { cat "$E/last.log"; fail "save with failing mirror rc!=0"; }
assert_contains "$E/last.log" "SAVE SUCCESS"
assert_contains "$E/last.log" "Telegram mirror FAILED"
TS_FAIL=$(ls "$E"/registry/state-*.done | sort | tail -1); TS_FAIL=${TS_FAIL##*state-}; TS_FAIL=${TS_FAIL%.done}
printf 'version-2c\n' > "$STATE_DIR/workspaces/hello.txt"
run_save
TS2=$(ls "$E"/registry/state-*.done | sort | tail -1); TS2=${TS2##*state-}; TS2=${TS2%.done}
python3 - "$FAKE_TG_STATE" "$TS_FAIL" <<'PY' || fail "failed checkpoint was not backfilled"
import json, sys
d = json.load(open(sys.argv[1]))
names = [m["filename"] or "" for m in d["messages"]]
assert any(n.startswith(f"state-{sys.argv[2]}.enc.") for n in names), f"backfill missing for {sys.argv[2]}"
assert len(d["channels"]) == 1
PY

# 3. Tie restore (both stores at TS2): GitHub wins.
wipe_state
run_restore
assert_contains "$E/last.log" "is not newer than GitHub"
assert_content x "version-2c"

# 4. GitHub loses TS2: Telegram (strictly newer) wins the restore.
rm -f "$E"/registry/state-"$TS2".*
wipe_state
run_restore
assert_contains "$E/last.log" "restoring from Telegram"
assert_contains "$E/last.log" "RESTORE SUCCESS: Telegram snapshot"
assert_content x "version-2c"

# 5. No TG secrets: pure legacy GitHub restore (TS1 is the newest GitHub copy left).
wipe_state
TG_API_ID="" TG_API_HASH="" TG_SESSION_STRING="" bash "$T" restore >"$E/last.log" 2>&1 \
  || { cat "$E/last.log"; fail "gh-only restore rc!=0"; }
assert_not_contains "$E/last.log" "checking Telegram mirror"
assert_content x "version-2b"

# 6. Unconfigured and partially configured saves still succeed on GitHub alone.
printf 'version-3\n' > "$STATE_DIR/workspaces/hello.txt"
TG_API_ID="" TG_API_HASH="" TG_SESSION_STRING="" bash "$T" save >"$E/last.log" 2>&1 \
  || { cat "$E/last.log"; fail "gh-only save rc!=0"; }
assert_contains "$E/last.log" "SAVE SUCCESS"
assert_not_contains "$E/last.log" "Telegram mirror:"
printf 'version-4\n' > "$STATE_DIR/workspaces/hello.txt"
TG_API_ID="123456" TG_API_HASH="" TG_SESSION_STRING="" bash "$T" save >"$E/last.log" 2>&1 \
  || { cat "$E/last.log"; fail "partial-config save rc!=0"; }
assert_contains "$E/last.log" "partially configured"
assert_contains "$E/last.log" "SAVE SUCCESS"

# 7. Telegram-only copies all corrupt + GitHub empty: refuse the empty boot instead of
#    marking an empty state restored over the only remaining copies.
rm -f "$E"/registry/state-*
python3 - "$FAKE_TG_STATE" <<'PY' || fail "corrupt fixture setup"
import base64, json, sys
p = sys.argv[1]
d = json.load(open(p))
for m in d["messages"]:
    if m["filename"] and ".enc." in m["filename"]:
        m["content_b64"] = base64.b64encode(b"corrupted").decode()
json.dump(d, open(p, "w"))
PY
wipe_state
if bash "$T" restore >"$E/last.log" 2>&1; then
  fail "restore should refuse empty boot when only corrupt Telegram copies remain"
fi
assert_contains "$E/last.log" "refusing empty boot"

echo "E2E PASS: telegram mirror save/restore scenarios"
