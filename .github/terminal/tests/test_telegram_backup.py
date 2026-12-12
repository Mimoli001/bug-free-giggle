"""Tests for telegram-backup.py against the in-memory fake Telethon in fake_telethon/.

Run: python3 -m unittest discover -s .github/terminal/tests
No network and no third-party packages are needed: the fake package is put first on sys.path.
"""
import asyncio
import hashlib
import importlib.util
import json
import os
import sys
import tempfile
import unittest
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE / "fake_telethon"))
spec = importlib.util.spec_from_file_location(
    "telegram_backup", HERE.parent / "telegram-backup.py")
tg = importlib.util.module_from_spec(spec)
spec.loader.exec_module(tg)

import telethon as fake_telethon  # noqa: E402  (the fake package)


def make_stage(tmp, ts, nchunks=2, size=300):
    stage = Path(tmp) / f"stage-{ts}"
    stage.mkdir(parents=True)
    lines = []
    for i in range(nchunks):
        name = f"state-{ts}.enc.{i:03d}"
        data = (f"chunk-{ts}-{i}-".encode() * (size // 10))[:size]
        (stage / name).write_bytes(data)
        lines.append(f"{hashlib.sha256(data).hexdigest()}  {name}")
    (stage / f"state-{ts}.done").write_text("\n".join(lines) + "\n")
    return str(stage)


def make_cfg(ts, stage_dir, keep=10, title=None):
    repo = "owner/bug-free-giggle"
    return tg.Config(
        api_id=123456, api_hash="f" * 32, session_string="FAKE-SESSION-STRING",
        repo=repo, tag="terminal-state", ts=ts, stage_dir=stage_dir,
        keep=keep, retries=3,
        title=title or tg.default_title(repo, "terminal-state"),
        about=tg.channel_about(repo, "terminal-state"), run_url="")


def quiet_log(msg):
    pass


class PureLogicTests(unittest.TestCase):
    def test_title_and_about(self):
        self.assertEqual(tg.default_title("owner/repo-x", "terminal-state"),
                         "🔒 repo-x backup (terminal-state)")
        self.assertEqual(tg.default_title("owner/repo-x", "terminal-state", "  my chan\n"),
                         "my chan")
        about = tg.channel_about("owner/repo-x", "terminal-state")
        self.assertTrue(about.startswith(tg.MARKER))
        self.assertLessEqual(len(about), 255)

    def test_parse_keep(self):
        self.assertEqual(tg.parse_keep("10"), 10)
        self.assertEqual(tg.parse_keep(""), 10)
        self.assertEqual(tg.parse_keep("0"), 10)
        self.assertEqual(tg.parse_keep("junk"), 10)
        self.assertEqual(tg.parse_keep("3"), 3)

    def test_classify(self):
        self.assertEqual(tg.classify("cap", "state-1755000000000000000000001.enc.007"),
                         ("chunk", "1755000000000000000000001"))
        self.assertEqual(tg.classify("", "state-123.done"), ("done", "123"))
        self.assertEqual(tg.classify("", "state-123.json"), ("meta", "123"))
        self.assertEqual(tg.classify("📦 CHECKPOINT · state-9\ncheckpoint=9", None),
                         ("header", "9"))
        self.assertEqual(tg.classify("📂 INDEX · x", None), ("index", None))
        self.assertIsNone(tg.classify("hello", "random.txt"))
        self.assertIsNone(tg.classify("", "state-123.enc.1"))  # not a 3-digit part name

    def test_retention_plan(self):
        def grp(ts, done=True):
            return {"ts": ts, "ids": [int(ts)], "header_id": 1,
                    "done_id": 2 if done else None, "meta_id": None, "chunks": {}, "total_bytes": 0}
        groups = {str(1000 + i): grp(str(1000 + i)) for i in range(12)}
        groups["2000"] = grp("2000", done=False)  # incomplete newer group: never kept
        kept, delete = tg.retention_plan(groups, keep=10, current_ts="1011")
        self.assertEqual(len(kept), 10)
        self.assertEqual(kept[0], "1011")
        self.assertIn(1000, delete)   # oldest two complete fall off
        self.assertIn(1001, delete)
        self.assertIn(2000, delete)   # incomplete group removed
        self.assertNotIn(1011, delete)
        # Empty complete set must delete nothing (unparseable listing safety).
        kept2, delete2 = tg.retention_plan({"5": grp("5", done=False)}, keep=10, current_ts="5")
        self.assertEqual((kept2, delete2), ([], []))

    def test_sort_key_legacy_variable_width(self):
        older_25 = "1755000000000000000" + "123456"   # 25 digits, older epoch-ns
        newer_24 = "1755000001000000000" + "12345"    # 24 digits, newer epoch-ns
        self.assertEqual(sorted([newer_24, older_25], key=tg.sort_key_ts)[0], older_25)

    def test_scrub(self):
        self.assertEqual(tg.scrub("hash=abc session=xyz", ["abc", "xyz"]), "hash=*** session=***")

    def test_load_config(self):
        env = {"TG_API_ID": "123", "TG_API_HASH": "h" * 32, "TG_SESSION_STRING": "s",
               "TG_CHECKPOINT_TS": "1755", "TG_STAGE_DIR": "/tmp/x",
               "GITHUB_REPOSITORY": "o/r", "GITHUB_RUN_ID": "42",
               "GITHUB_SERVER_URL": "https://github.com"}
        cfg = tg.load_config(env)
        self.assertEqual(cfg.api_id, 123)
        self.assertEqual(cfg.keep, 10)
        self.assertTrue(cfg.run_url.endswith("/o/r/actions/runs/42"))
        with self.assertRaises(tg.MirrorError):
            tg.load_config(dict(env, TG_API_ID="12a"))
        with self.assertRaises(tg.MirrorError):
            tg.load_config(dict(env, TG_SESSION_STRING=""))


class MirrorFlowTests(unittest.TestCase):
    TS = "1755000000000000000000001"

    def run_mirror(self, client, cfg):
        return asyncio.run(tg.run_mirror(client, cfg, quiet_log))

    def test_create_upload_verify_and_index(self):
        with tempfile.TemporaryDirectory() as tmp:
            stage = make_stage(tmp, self.TS)
            client = fake_telethon.TelegramClient()
            result = self.run_mirror(client, make_cfg(self.TS, stage))
            self.assertFalse(result["already"])
            self.assertEqual(len(client._channels), 1)
            ch = client._channels[0]
            self.assertTrue(ch.broadcast)
            self.assertIsNone(ch.username)  # private: no username assigned
            msgs = client.channel_messages(ch)
            groups, index_ids = tg.build_groups(
                [{"id": m.id, "text": m.text,
                  "filename": m.document.attributes[0].file_name if m.document else None,
                  "size": m.document.size if m.document else None} for m in msgs])
            g = groups[self.TS]
            self.assertEqual(len(g["chunks"]), 2)
            self.assertIsNotNone(g["done_id"])
            self.assertIsNotNone(g["meta_id"])
            header = next(m for m in msgs if m.id == g["header_id"])
            self.assertIn("status=complete", header.text)
            self.assertEqual(len(index_ids), 1)
            self.assertEqual(ch.pinned_msg_id, index_ids[0])
            # Meta file left in staging carries the chunk message ids.
            meta = json.loads((Path(stage) / f"state-{self.TS}.json").read_text())
            self.assertEqual([c["message_id"] for c in meta["chunks"]],
                             [g["chunks"]["000"], g["chunks"]["001"]])
            self.assertEqual(meta["total_bytes"], 600)

    def test_existing_channel_reused_never_duplicated(self):
        with tempfile.TemporaryDirectory() as tmp:
            stage = make_stage(tmp, self.TS)
            cfg = make_cfg(self.TS, stage)
            client = fake_telethon.TelegramClient()
            existing = client.add_channel(fake_telethon.FakeChannel(
                777, cfg.title, about=cfg.about, creator=True))
            self.run_mirror(client, cfg)
            self.assertEqual(len(client._channels), 1)
            self.assertIs(client._channels[0], existing)

    def test_min_dialog_entity_matched_by_dialog_name(self):
        with tempfile.TemporaryDirectory() as tmp:
            stage = make_stage(tmp, self.TS)
            cfg = make_cfg(self.TS, stage)
            client = fake_telethon.TelegramClient()
            existing = client.add_channel(fake_telethon.FakeChannel(
                888, "", about=cfg.about, creator=True))
            existing.dialog_name = cfg.title  # min entity: no title, dialog name carries it
            self.run_mirror(client, cfg)
            self.assertEqual(len(client._channels), 1)
            self.assertIs(client._channels[0], existing)

    def test_non_admined_same_title_channel_is_not_used(self):
        with tempfile.TemporaryDirectory() as tmp:
            stage = make_stage(tmp, self.TS)
            cfg = make_cfg(self.TS, stage)
            client = fake_telethon.TelegramClient()
            client.add_channel(fake_telethon.FakeChannel(
                777, cfg.title, about=cfg.about, creator=False, role="member"))
            self.run_mirror(client, cfg)
            self.assertEqual(len(client._channels), 2)  # ours created alongside

    def test_idempotent_second_run_uploads_nothing(self):
        with tempfile.TemporaryDirectory() as tmp:
            stage = make_stage(tmp, self.TS)
            client = fake_telethon.TelegramClient()
            cfg = make_cfg(self.TS, stage)
            self.run_mirror(client, cfg)
            ch = client._channels[0]
            count = len(client.channel_messages(ch))
            again = self.run_mirror(client, cfg)
            self.assertTrue(again["already"])
            self.assertEqual(len(client.channel_messages(ch)), count)

    def test_retention_keeps_newest_ten(self):
        with tempfile.TemporaryDirectory() as tmp:
            client = fake_telethon.TelegramClient()
            stamps = [f"1755000000{i:09d}000001" for i in range(12)]
            for ts in stamps:
                stage = make_stage(tmp, ts, nchunks=1, size=50)
                self.run_mirror(client, make_cfg(ts, stage))
            ch = client._channels[0]
            msgs = client.channel_messages(ch)
            groups, index_ids = tg.build_groups(
                [{"id": m.id, "text": m.text,
                  "filename": m.document.attributes[0].file_name if m.document else None,
                  "size": m.document.size if m.document else None} for m in msgs])
            complete = [ts for ts, g in groups.items() if g["done_id"] is not None]
            self.assertEqual(sorted(complete, key=tg.sort_key_ts), stamps[2:])
            self.assertNotIn(stamps[0], groups)
            index_text = next(m.text for m in msgs if m.id == index_ids[0])
            self.assertIn(stamps[-1], index_text)
            self.assertNotIn(stamps[0], index_text)

    def test_failed_upload_rolls_back_only_that_checkpoint(self):
        with tempfile.TemporaryDirectory() as tmp:
            client = fake_telethon.TelegramClient()
            first = make_stage(tmp, self.TS)
            self.run_mirror(client, make_cfg(self.TS, first))
            ch = client._channels[0]
            before = len(client.channel_messages(ch))
            bad_ts = "1755000001000000000000002"
            bad = make_stage(tmp, bad_ts)
            client.fail_send_file_times = 99  # every chunk upload fails (single attempt, fast test)
            bad_cfg = make_cfg(bad_ts, bad)
            bad_cfg.retries = 1
            with self.assertRaises(RuntimeError):
                self.run_mirror(client, bad_cfg)
            msgs = client.channel_messages(ch)
            self.assertEqual(len(msgs), before)  # header rolled back too
            self.assertFalse(any(bad_ts in (m.text or "") for m in msgs))


class RestoreFlowTests(unittest.TestCase):
    def test_restore_downloads_newest_complete_and_verifies(self):
        with tempfile.TemporaryDirectory() as tmp:
            client = fake_telethon.TelegramClient()
            ts_old, ts_new = "1755000000000000000000001", "1755000001000000000000002"
            for ts in (ts_old, ts_new):
                stage = make_stage(tmp, ts)
                asyncio.run(tg.run_mirror(client, make_cfg(ts, stage), quiet_log))
            dest = str(Path(tmp) / "restore-out")
            cfg = make_cfg(ts_new, dest)  # ts field unused in restore mode
            got = asyncio.run(tg.run_restore(client, cfg, quiet_log))
            self.assertEqual(got, ts_new)
            self.assertEqual((Path(dest) / "ts.txt").read_text().strip(), ts_new)
            # Downloaded bytes are the original chunk bytes (manifest-verified inside).
            orig = (Path(tmp) / f"stage-{ts_new}" / f"state-{ts_new}.enc.000").read_bytes()
            self.assertEqual((Path(dest) / f"state-{ts_new}.enc.000").read_bytes(), orig)

    def test_restore_info_reports_newest_without_downloading(self):
        with tempfile.TemporaryDirectory() as tmp:
            client = fake_telethon.TelegramClient()
            for ts in ("1755000000000000000000001", "1755000001000000000000002"):
                stage = make_stage(tmp, ts)
                asyncio.run(tg.run_mirror(client, make_cfg(ts, stage), quiet_log))
            dest = Path(tmp) / "info-out"
            cfg = make_cfg("1755000001000000000000002", str(dest))
            got = asyncio.run(tg.run_restore_info(client, cfg, quiet_log))
            self.assertEqual(got, "1755000001000000000000002")
            self.assertEqual([p.name for p in dest.iterdir()], ["ts.txt"])  # no chunk downloads

    def test_restore_without_channel_returns_none_and_creates_nothing(self):
        with tempfile.TemporaryDirectory() as tmp:
            client = fake_telethon.TelegramClient()
            cfg = make_cfg("1755000000000000000000001", str(Path(tmp) / "out"))
            got = asyncio.run(tg.run_restore(client, cfg, quiet_log))
            self.assertIsNone(got)
            self.assertEqual(client._channels, [])

    def test_restore_detects_corrupt_download(self):
        with tempfile.TemporaryDirectory() as tmp:
            client = fake_telethon.TelegramClient()
            ts = "1755000000000000000000001"
            stage = make_stage(tmp, ts)
            asyncio.run(tg.run_mirror(client, make_cfg(ts, stage), quiet_log))
            ch = client._channels[0]
            for m in client.channel_messages(ch):
                if m.document:
                    m._content = b"corrupted-bytes"
            cfg = make_cfg(ts, str(Path(tmp) / "out"))
            with self.assertRaises(tg.MirrorError):
                asyncio.run(tg.run_restore(client, cfg, quiet_log))


class DiscoveryHardeningTests(unittest.TestCase):
    TS = "1755000000000000000000001"

    def run_mirror(self, client, cfg):
        return asyncio.run(tg.run_mirror(client, cfg, quiet_log))

    def test_same_title_without_proof_is_not_adopted(self):
        with tempfile.TemporaryDirectory() as tmp:
            stage = make_stage(tmp, self.TS)
            cfg = make_cfg(self.TS, stage)
            client = fake_telethon.TelegramClient()
            stranger = client.add_channel(fake_telethon.FakeChannel(
                901, cfg.title, about="", creator=False, role="admin"))
            self.run_mirror(client, cfg)
            self.assertEqual(len(client._channels), 2)  # a fresh proven channel was created
            self.assertEqual(client.channel_messages(stranger), [])

    def test_proven_public_channel_is_refused(self):
        with tempfile.TemporaryDirectory() as tmp:
            stage = make_stage(tmp, self.TS)
            cfg = make_cfg(self.TS, stage)
            client = fake_telethon.TelegramClient()
            client.add_channel(fake_telethon.FakeChannel(
                902, cfg.title, about=cfg.about, creator=True, username="somepublicchan"))
            with self.assertRaises(tg.MirrorError):
                self.run_mirror(client, cfg)
            self.assertEqual(len(client._channels), 1)  # refused, not duplicated around

    def test_admin_not_creator_with_marker_is_reused(self):
        with tempfile.TemporaryDirectory() as tmp:
            stage = make_stage(tmp, self.TS)
            cfg = make_cfg(self.TS, stage)
            client = fake_telethon.TelegramClient()
            existing = client.add_channel(fake_telethon.FakeChannel(
                903, cfg.title, about=cfg.about, creator=False, role="admin"))
            self.run_mirror(client, cfg)
            self.assertEqual(len(client._channels), 1)
            self.assertIs(client._channels[0], existing)

    def test_retitled_marker_channel_is_found_and_renamed(self):
        with tempfile.TemporaryDirectory() as tmp:
            stage = make_stage(tmp, self.TS)
            cfg = make_cfg(self.TS, stage)
            client = fake_telethon.TelegramClient()
            existing = client.add_channel(fake_telethon.FakeChannel(
                904, "an old title entirely", about=cfg.about, creator=True))
            self.run_mirror(client, cfg)
            self.assertEqual(len(client._channels), 1)
            self.assertIs(client._channels[0], existing)
            self.assertEqual(existing.title, cfg.title)


class RestoreSelectTests(unittest.TestCase):
    OLD = "1755000000000000000000001"
    NEW = "1755000001000000000000002"

    def _seed(self, tmp, client):
        for ts in (self.OLD, self.NEW):
            stage = make_stage(tmp, ts)
            asyncio.run(tg.run_mirror(client, make_cfg(ts, stage), quiet_log))

    def test_select_skips_download_when_github_is_newer_or_tied(self):
        with tempfile.TemporaryDirectory() as tmp:
            client = fake_telethon.TelegramClient()
            self._seed(tmp, client)
            dest = Path(tmp) / "sel"
            cfg = make_cfg(self.NEW, str(dest))
            cfg.github_ts = self.NEW
            got = asyncio.run(tg.run_restore_select(client, cfg, quiet_log))
            self.assertIsNone(got)
            self.assertEqual([p.name for p in dest.iterdir()], ["ts.txt"])  # nothing downloaded

    def test_select_downloads_when_telegram_is_newer_and_honors_exclude(self):
        with tempfile.TemporaryDirectory() as tmp:
            client = fake_telethon.TelegramClient()
            self._seed(tmp, client)
            dest = Path(tmp) / "sel2"
            cfg = make_cfg(self.NEW, str(dest))
            cfg.github_ts = self.OLD
            self.assertEqual(asyncio.run(tg.run_restore_select(client, cfg, quiet_log)), self.NEW)
            dest2 = Path(tmp) / "sel3"
            cfg2 = make_cfg(self.NEW, str(dest2))
            cfg2.github_ts = "1754000000000000000000000"
            cfg2.exclude_ts = (self.NEW,)
            self.assertEqual(asyncio.run(tg.run_restore_select(client, cfg2, quiet_log)), self.OLD)

    def test_future_stamps_are_not_plausible_candidates(self):
        groups = {
            "9999999999000000000000001": {"ts": "x", "done_id": 1, "header_id": 1, "chunks": {"000": 1}},
            self.OLD: {"ts": "x", "done_id": 2, "header_id": 2, "chunks": {"000": 2}},
        }
        self.assertEqual(tg._newest_complete(groups), self.OLD)

    def test_manifest_validation_rejects_traversal_and_duplicates(self):
        good_sha = "a" * 64
        with self.assertRaises(tg.MirrorError):
            tg.parse_manifest(f"{good_sha}  ../escape.enc.000\n", self.OLD)
        with self.assertRaises(tg.MirrorError):
            tg.parse_manifest(f"{good_sha}  state-{self.OLD}.enc.000\n"
                              f"{good_sha}  state-{self.OLD}.enc.000\n", self.OLD)
        parsed = tg.parse_manifest(f"{good_sha}  state-{self.OLD}.enc.000\n", self.OLD)
        self.assertEqual(parsed, {f"state-{self.OLD}.enc.000": good_sha})


class MirrorCheckAndHmacTests(unittest.TestCase):
    TS = "1755000000000000000000001"

    def test_mirror_check_matches_parts_and_sizes(self):
        with tempfile.TemporaryDirectory() as tmp:
            stage = make_stage(tmp, self.TS)
            client = fake_telethon.TelegramClient()
            asyncio.run(tg.run_mirror(client, make_cfg(self.TS, stage), quiet_log))
            cfg = make_cfg(self.TS, str(Path(tmp) / "unused"))
            cfg.expect_parts = {"000": 300, "001": 300}
            self.assertTrue(asyncio.run(tg.run_mirror_check(client, cfg, quiet_log)))
            cfg.expect_parts = {"000": 300, "001": 999}
            self.assertFalse(asyncio.run(tg.run_mirror_check(client, cfg, quiet_log)))
            cfg.expect_parts = {"000": 300}
            self.assertFalse(asyncio.run(tg.run_mirror_check(client, cfg, quiet_log)))

    @staticmethod
    def _key():
        return hashlib.sha256(b"test-passphrase").hexdigest()

    def test_hmac_roundtrip_and_tamper_rejection(self):
        with tempfile.TemporaryDirectory() as tmp:
            stage = make_stage(tmp, self.TS)
            client = fake_telethon.TelegramClient()
            cfg = make_cfg(self.TS, stage)
            cfg.restore_key = self._key()
            asyncio.run(tg.run_mirror(client, cfg, quiet_log))
            dest = str(Path(tmp) / "restore-ok")
            rcfg = make_cfg(self.TS, dest)
            rcfg.restore_key = self._key()
            self.assertEqual(asyncio.run(tg.run_restore(client, rcfg, quiet_log)), self.TS)
            # Tamper with the metadata HMAC inside the channel: restore must now fail closed.
            ch = client._channels[0]
            for m in client.channel_messages(ch):
                if m.document and m.document.attributes[0].file_name.endswith(".json"):
                    meta = json.loads(m._content.decode())
                    self.assertIn("manifest_hmac", meta)
                    meta["manifest_hmac"] = "0" * 64
                    m._content = json.dumps(meta).encode()
            dest2 = str(Path(tmp) / "restore-bad")
            rcfg2 = make_cfg(self.TS, dest2)
            rcfg2.restore_key = self._key()
            with self.assertRaises(tg.MirrorError):
                asyncio.run(tg.run_restore(client, rcfg2, quiet_log))


class RetentionExactCapTests(unittest.TestCase):
    def test_cap_is_exact_even_for_older_current(self):
        def grp(ts):
            return {"ts": ts, "ids": [int(ts)], "header_id": 1, "done_id": 2,
                    "meta_id": None, "chunks": {}, "chunk_sizes": {}, "total_bytes": 0}
        groups = {str(2000 + i): grp(str(2000 + i)) for i in range(12)}
        kept, delete = tg.retention_plan(groups, keep=10, current_ts="2000")
        self.assertEqual(len(kept), 10)
        self.assertNotIn("2000", kept)
        self.assertIn(2000, delete)


if __name__ == "__main__":
    unittest.main()
