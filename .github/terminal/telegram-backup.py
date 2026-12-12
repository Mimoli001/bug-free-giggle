#!/usr/bin/env python3
"""Mirror one verified GitHub checkpoint to a private Telegram channel (user account, MTProto).

The GitHub release stays authoritative: terminal.sh downloads the just-verified chunk assets from
it and hands this script the staging directory, so a Telegram-side failure can be rolled back
without ever touching the GitHub copy. Telethon (a *user* session from TG_SESSION_STRING, not the
Bot API) is used because bot uploads cap at 50 MB and bots cannot create/manage channels, while
this mirror uploads the same 200 MiB chunks the GitHub release holds.

Channel ownership is discovered, never assumed: dialogs are scanned for a broadcast channel we
administer whose "about" carries our marker or which holds our pinned INDEX message -- title
alone is never proof, and a proven channel with a public username is refused. Only when no such
channel exists (and verification did not fail transiently, which would risk a duplicate) is one
created -- CreateChannelRequest takes no username, so the result is private (invite-link only).
A marker-proven channel found under a stale title is renamed to the configured title.

Layout inside the channel, per checkpoint (nothing else is ever deleted):
  * one header text message ("📦 CHECKPOINT · state-<ts>", machine line checkpoint=<ts>)
  * one document per chunk, original GitHub asset name state-<ts>.enc.NNN, caption carries
    checkpoint/part/sha256
  * state-<ts>.json metadata document (chunk message ids, sizes, repo, run URL, encryption note)
  * state-<ts>.done manifest document, uploaded LAST (the completeness signal, as on GitHub)
  * one pinned INDEX message listing the kept checkpoints, edited after every successful mirror
Retention keeps the newest TG_BACKUP_KEEP (default 10) *complete* (has .done) checkpoints and
deletes every message of any other checkpoint group we can recognise -- incomplete groups left by
a killed upload included. Unrecognised messages and the INDEX message are never deleted.

Secrets (TG_API_ID / TG_API_HASH / TG_SESSION_STRING) are read from the environment only and are
scrubbed from every line this script prints; they never appear in argv, logs, or Telegram text.

Restore is the mirror image, in two phases so a boot never downloads a copy it will discard:
"restore-info" only reports the channel's newest complete stamp; the caller (terminal.sh)
compares it with GitHub's newest and, only if Telegram is strictly newer, runs "restore" to
download that one checkpoint, verified against its own .done manifest. A tie keeps GitHub.
"restore-select" folds both phases into one connection for the caller: given GitHub's newest
stamp it downloads only a strictly newer Telegram checkpoint. "mirror-check" is the preflight
counterpart for mirror: it reports whether a checkpoint is already mirrored (part set + sizes)
so the caller need not re-download it from GitHub. Checkpoint metadata carries an HMAC keyed by
STATE_PASSPHRASE over the manifest, so a channel-side forgery cannot pass restore verification.
"""
import asyncio
import hashlib
import hmac
import json
import logging
import os
import re
import signal
import sys
import time
from datetime import datetime, timezone
from pathlib import Path

try:
    from telethon import TelegramClient
    from telethon.sessions import StringSession
except Exception:  # telethon is installed by the workflow only when the mirror is configured
    TelegramClient = None
    StringSession = None

# Telethon's own logger writes request reprs (phone numbers, raw TL objects) to stderr, bypassing
# scrub() below entirely. Nothing of value may ride that channel: silence it unconditionally.
logging.getLogger("telethon").disabled = True

MARKER = "bug-free-giggle-telegram-backup-v1"
INDEX_PREFIX = "📂 INDEX"
HEADER_PREFIX = "📦 CHECKPOINT"
CHUNK_RE = re.compile(r"^state-(\d+)\.enc\.(\d{3})$")  # split -a 3 (as state-upload-chunk.sh enforces)
DONE_RE = re.compile(r"^state-(\d+)\.done$")
META_RE = re.compile(r"^state-(\d+)\.json$")
HEADER_TS_RE = re.compile(r"checkpoint=(\d+)")
HEADER_FALLBACK_RE = re.compile(r"state-(\d+)")
DELETE_BATCH = 100


class MirrorError(RuntimeError):
    pass


class Config:
    def __init__(self, **kw):
        self.__dict__.update(kw)

    @property
    def secrets(self):
        return [self.session_string, self.api_hash, str(self.api_id)]


def scrub(text, secrets):
    out = str(text)
    for secret in secrets or ():
        if secret:
            out = out.replace(str(secret), "***")
    return out


def make_log(secrets=()):
    def log(msg):
        print(f"[telegram-backup] {scrub(msg, secrets)}", flush=True)
    return log


def parse_keep(raw, default=10):
    try:
        keep = int(str(raw).strip())
    except (TypeError, ValueError):
        return default
    return keep if 1 <= keep <= 100 else default


def parse_retries(raw, default=3):
    try:
        retries = int(str(raw).strip())
    except (TypeError, ValueError):
        return default
    return retries if 1 <= retries <= 5 else default


def parse_api_id(raw):
    raw = str(raw or "").strip()
    if not raw.isdigit():
        raise MirrorError("TG_API_ID is not numeric")
    return int(raw)


def default_title(repo, tag, override=""):
    title = re.sub(r"\s+", " ", str(override or "")).strip()[:128]
    if title:
        return title
    repo_name = str(repo or "").rsplit("/", 1)[-1] or "terminal-state"
    return f"🔒 {repo_name} backup ({tag})"[:128]


def channel_about(repo, tag):
    # Marker first: the about text is capped at 255 chars, so the tail is what gets truncated.
    about = (f"{MARKER} repo={repo} tag={tag} · Private encrypted checkpoint backup. "
             "Managed automatically; keep the pinned INDEX message.")
    return about[:255]


def sort_key_ts(ts):
    """Chronological key matching sort_stamps(): the 19-digit epoch-ns prefix ranks first."""
    ts = str(ts)
    head = ts[:19]
    return (int(head) if head.isdigit() else 0, ts)


def ts_to_iso(ts):
    ts = str(ts)
    if len(ts) >= 10 and ts[:10].isdigit():
        return datetime.fromtimestamp(int(ts[:10]), tz=timezone.utc).strftime("%Y-%m-%d %H:%M:%S UTC")
    return ts


def human_bytes(n):
    n = float(n or 0)
    for unit in ("B", "KiB", "MiB", "GiB", "TiB"):
        if n < 1024 or unit == "TiB":
            return f"{n:.0f} {unit}" if unit == "B" else f"{n:.1f} {unit}"
        n /= 1024
    return f"{n:.1f} TiB"


# --------------------------------------------------------------- pure message classification

def classify(text, filename):
    """(kind, ts) for one channel message; kind in header/index/chunk/done/meta, else None.

    A document filename is authoritative when present (it is the GitHub asset name); the header
    machine line is the fallback for text messages. Anything unrecognised returns None and is
    therefore never counted, listed, or deleted by retention.
    """
    text = text or ""
    filename = filename or ""
    if text.startswith(INDEX_PREFIX):
        return ("index", None)
    m = CHUNK_RE.match(filename)
    if m:
        return ("chunk", m.group(1))
    m = DONE_RE.match(filename)
    if m:
        return ("done", m.group(1))
    m = META_RE.match(filename)
    if m:
        return ("meta", m.group(1))
    if HEADER_PREFIX in text:
        m = HEADER_TS_RE.search(text) or HEADER_FALLBACK_RE.search(text)
        if m:
            return ("header", m.group(1))
    return None


def build_groups(infos):
    """Group message infos ({id,text,filename,size}) by checkpoint ts. Returns (groups, index_ids)."""
    groups = {}
    index_ids = []
    for info in infos:
        classified = classify(info.get("text"), info.get("filename"))
        if classified is None:
            continue
        kind, ts = classified
        if kind == "index":
            index_ids.append(info["id"])
            continue
        g = groups.setdefault(ts, {"ts": ts, "ids": [], "header_id": None, "done_id": None,
                                    "meta_id": None, "chunks": {}, "chunk_sizes": {},
                                    "total_bytes": 0})
        g["ids"].append(info["id"])
        if kind == "header" and g["header_id"] is None:
            g["header_id"] = info["id"]
        elif kind == "done":
            g["done_id"] = info["id"]
        elif kind == "meta":
            g["meta_id"] = info["id"]
        elif kind == "chunk":
            m = CHUNK_RE.match(info.get("filename") or "")
            if m:
                # A retried upload can leave a duplicate part; total_bytes counts distinct
                # parts only, and the newest message for a part wins (see build_groups callers).
                part = m.group(2)
                if part in g["chunks"]:
                    g["total_bytes"] -= g["chunk_sizes"].get(part, 0)
                g["chunks"][part] = info["id"]
                g["chunk_sizes"][part] = int(info.get("size") or 0)
                g["total_bytes"] += g["chunk_sizes"][part]
    return groups, index_ids


def retention_plan(groups, keep, current_ts):
    """(kept_ts_desc, delete_ids): exactly the newest `keep` complete checkpoints survive.

    Complete means the .done manifest is present (uploaded last, so a present .done means every
    chunk landed). Incomplete groups are never kept, and the cap is exact -- when an older
    checkpoint is backfilled into a channel already holding `keep` newer ones, the backfill is
    the one pruned (the caller logs that). An empty complete set deletes nothing -- refusing to
    prune from an unparseable listing is the safe failure mode.
    """
    complete = sorted((ts for ts, g in groups.items() if g["done_id"] is not None),
                      key=sort_key_ts, reverse=True)
    if not complete:
        return [], []
    kept = complete[:keep]
    kept_set = set(kept)
    delete_ids = sorted(mid for ts, g in groups.items() if ts not in kept_set for mid in g["ids"])
    return kept, delete_ids


def parse_manifest(text, ts):
    """Validate a .done manifest for checkpoint ts -> {chunk_name: sha256}.

    One shared validator for upload staging and restore: every entry must be exactly a chunk
    name of this checkpoint (no absolute paths, no `..`, no duplicates).
    """
    expected = {}
    for line in str(text).splitlines():
        parts = line.split()
        if not parts:
            continue
        if len(parts) != 2 or not re.fullmatch(r"[0-9a-f]{64}", parts[0]):
            raise MirrorError(f"manifest for checkpoint {ts} has a malformed line")
        sha, name = parts
        m = CHUNK_RE.match(name)
        if not m or m.group(1) != str(ts):
            raise MirrorError(f"manifest for checkpoint {ts} holds an invalid entry: {name}")
        if name in expected:
            raise MirrorError(f"manifest for checkpoint {ts} repeats {name}")
        expected[name] = sha
    if not expected:
        raise MirrorError(f"manifest for checkpoint {ts} lists no chunks")
    return expected


def plausible_ts(ts):
    """True when a stamp's epoch-seconds prefix is a sane past (<= 1 day future skew)."""
    ts = str(ts)
    if len(ts) < 10 or not ts[:10].isdigit():
        return False
    secs = int(ts[:10])
    return 946684800 <= secs <= int(time.time()) + 86400


def _manifest_hmac(key_hex, ts, done_sha, chunk_shas):
    """HMAC over ts + manifest hash + ordered per-chunk hashes (key from STATE_PASSPHRASE)."""
    msg = f"{ts}|{done_sha}|" + "|".join(chunk_shas)
    return hmac.new(bytes.fromhex(key_hex), msg.encode(), hashlib.sha256).hexdigest()


def build_header(cfg, total_bytes, nchunks, status, done_id=None, meta_id=None):
    lines = [
        f"{HEADER_PREFIX} · state-{cfg.ts}",
        f"checkpoint={cfg.ts}",
        f"repo={cfg.repo}",
        f"release={cfg.tag} (assets state-{cfg.ts}.enc.*)",
        f"created_utc={ts_to_iso(cfg.ts)}",
        f"chunks={nchunks} total={human_bytes(total_bytes)} ({total_bytes} bytes)",
        "encryption=AES-256-CBC/PBKDF2 (openssl enc, STATE_PASSPHRASE)",
        f"status={status}",
    ]
    if meta_id is not None:
        lines.append(f"meta_message={meta_id}")
    if done_id is not None:
        lines.append(f"done_message={done_id} (complete: .done manifest present)")
    lines.append("Restore: download every chunk + .done in order, sha256sum -c, decrypt, untar.")
    return "\n".join(lines)


def build_chunk_caption(cfg, part, nparts, name, size, sha256):
    return (f"🧩 checkpoint={cfg.ts}\n"
            f"part {part}/{nparts} · {name}\n"
            f"size={size} bytes\n"
            f"sha256={sha256}")


def build_index(cfg, kept):
    """kept: list of group dicts (newest first), as produced by build_groups."""
    lines = [
        f"{INDEX_PREFIX} · {cfg.title}",
        MARKER,
        f"repo={cfg.repo} release={cfg.tag} · newest first · keeping {cfg.keep} complete checkpoint(s)",
        "Each checkpoint: header message + state-<ts>.enc.* chunk documents + state-<ts>.json "
        "metadata + state-<ts>.done manifest (uploaded last).",
        "",
    ]
    if not kept:
        lines.append("(no complete checkpoints yet)")
    for g in kept:
        lines.append(f"• state-{g['ts']} — {ts_to_iso(g['ts'])} — "
                     f"{len(g['chunks'])} chunk(s), {human_bytes(g['total_bytes'])}"
                     f" — header #{g['header_id']}")
    return "\n".join(lines)[:4000]


# --------------------------------------------------------------- staging directory

def _sha256_file(path):
    h = hashlib.sha256()
    with open(path, "rb") as fh:
        for block in iter(lambda: fh.read(1024 * 1024), b""):
            h.update(block)
    return h.hexdigest()


def read_stage(stage_dir, ts):
    """Validate the downloaded staging dir against its .done manifest; return chunk descriptors."""
    stage = Path(stage_dir)
    done_path = stage / f"state-{ts}.done"
    if not done_path.is_file():
        raise MirrorError(f"staging manifest state-{ts}.done is missing")
    expected = parse_manifest(done_path.read_text(encoding="utf-8", errors="replace"), ts)
    chunks = []
    for name in sorted(expected):
        m = CHUNK_RE.match(name)
        path = stage / name
        if not path.is_file():
            raise MirrorError(f"staged chunk {name} is missing before upload")
        size = path.stat().st_size
        if _sha256_file(path) != expected[name]:
            raise MirrorError(f"staged chunk {name} fails its manifest sha256; refusing to upload")
        chunks.append({"name": name, "part": m.group(2), "path": str(path),
                       "size": size, "sha256": expected[name]})
    extra = sorted(p.name for p in stage.iterdir()
                   if CHUNK_RE.match(p.name) and p.name not in expected)
    if extra:
        raise MirrorError(f"staging holds chunk(s) not in the manifest: {', '.join(extra[:3])}")
    if not chunks:
        raise MirrorError("staging manifest lists no chunks")
    return chunks, str(done_path), _sha256_file(done_path)


# --------------------------------------------------------------- Telethon request makers
# Indirected so unit tests can substitute fakes without a Telegram connection.

def make_create_request(title, about):
    from telethon.tl.functions.channels import CreateChannelRequest
    return CreateChannelRequest(title=title, about=about, broadcast=True, megagroup=False)


def make_full_request(channel):
    from telethon.tl.functions.channels import GetFullChannelRequest
    return GetFullChannelRequest(channel)


def make_participant_request(channel):
    from telethon.tl.functions.channels import GetParticipantRequest
    from telethon.tl.types import InputPeerSelf
    return GetParticipantRequest(channel, InputPeerSelf())


def make_title_request(channel, title):
    from telethon.tl.functions.channels import EditTitleRequest
    return EditTitleRequest(channel, title)


def make_client(cfg):
    if TelegramClient is None or StringSession is None:
        raise MirrorError("telethon is not installed in this environment")
    return TelegramClient(StringSession(cfg.session_string), cfg.api_id, cfg.api_hash,
                          flood_sleep_threshold=120,
                          device_model="bug-free-giggle telegram-mirror")


# --------------------------------------------------------------- channel discovery

async def _channel_about(client, channel):
    """(about_text, ok): ok=False marks a transient failure, distinct from an empty about --
    discovery must never create a duplicate channel because one check hiccuped."""
    try:
        full = await client(make_full_request(channel))
        full_chat = getattr(full, "full_chat", full)
        return getattr(full_chat, "about", "") or "", True
    except Exception:
        return "", False


async def _is_admin_or_creator(client, channel):
    """(is_admin, ok). GetParticipantRequest returns a channels.ChannelParticipant wrapper in
    real Telethon -- the participant object inside it is what carries the role."""
    if getattr(channel, "creator", False):
        return True, True
    try:
        result = await client(make_participant_request(channel))
    except Exception:
        return False, False
    if result is None:
        return False, True
    participant = getattr(result, "participant", result)
    if participant is None:
        return False, True
    type_name = type(participant).__name__
    return (type_name.endswith("Creator") or type_name.endswith("Admin")
            or getattr(participant, "admin_rights", None) is not None), True


async def _has_our_index(client, channel):
    """(has_index, ok)"""
    pinned_id = getattr(channel, "pinned_msg_id", None)
    if not pinned_id:
        return False, True
    try:
        got = await client.get_messages(channel, ids=pinned_id)
    except Exception:
        return False, False
    messages = got if isinstance(got, (list, tuple)) else [got]
    for msg in messages:
        if msg is not None and ((getattr(msg, "text", None) or getattr(msg, "message", "") or "")
                                .startswith(INDEX_PREFIX)):
            return True, True
    return False, True


async def _collect_dialogs(client, cfg, log):
    async def collect():
        out = []
        async for dialog in client.iter_dialogs(archived=None):
            entity = getattr(dialog, "entity", dialog)
            if getattr(entity, "broadcast", False) is not True:
                continue
            if getattr(entity, "megagroup", False):
                continue
            out.append(entity)
        return out
    return await _retry(collect, "dialog scan", cfg, log)


async def ensure_channel(client, cfg, log, create=True):
    """Reuse the managed private channel if it exists; create it (without a username => private)
    only when no administered channel proves ownership via our about-marker or pinned INDEX.
    Title alone never qualifies (an adopted wrong channel would receive uploads and retention
    deletes). A proven channel with a public username is refused. If verification of a plausible
    candidate fails transiently, the attempt fails instead of creating a duplicate. With
    create=False (restore) a missing channel yields None -- loading must never create artifacts."""
    entities = await _collect_dialogs(client, cfg, log)
    # Pass 1: title-matching or title-less (min) entities. Pass 2 (only if pass 1 proved
    # nothing): every remaining broadcast entity, matched by marker in about -- this is what
    # keeps a renamed/retitled managed channel discoverable instead of duplicated.
    def _title_of(entity):
        return getattr(entity, "title", None) or ""
    best = None
    best_score = 0  # proof required: score must reach 2 (marker or INDEX)
    uncertain = False
    proven_public = None

    async def _evaluate(entity):
        nonlocal best, best_score, uncertain, proven_public
        try:
            entity = await client.get_entity(entity)  # upgrade a possible min entity
        except Exception:
            pass
        about, about_ok = await _channel_about(client, entity)
        admin, admin_ok = await _is_admin_or_creator(client, entity)
        has_index, index_ok = await _has_our_index(client, entity)
        if not (about_ok and admin_ok and index_ok):
            # Could not verify this candidate: remember it, but do not let a transient
            # failure silently downgrade a proven channel or trigger creation below.
            if _title_of(entity) == cfg.title or not _title_of(entity) or MARKER in about:
                uncertain = True
            return
        if not admin:
            return  # never post into (or retain from) a channel we do not administer
        score = ((2 if MARKER in about else 0) + (2 if has_index else 0)
                 + (1 if getattr(entity, "creator", False) else 0))
        if score >= 2 and score > best_score:
            if getattr(entity, "username", None):
                proven_public = entity
                return
            best, best_score = entity, score

    pass1 = [e for e in entities if _title_of(e) == cfg.title or not _title_of(e)]
    for entity in pass1:
        await _evaluate(entity)
    if best is None and proven_public is None:
        for entity in entities:
            if _title_of(entity) == cfg.title or not _title_of(entity):
                continue
            await _evaluate(entity)
            if best is not None:
                break
    if best is None and proven_public is not None:
        raise MirrorError("the managed Telegram channel has a public username; remove it in "
                          "Telegram settings (channel stays invite-only) or delete the channel "
                          "so a private one is recreated")
    if best is None:
        if uncertain:
            raise MirrorError("managed channel verification failed transiently; refusing to "
                              "create a duplicate channel")
        if not create:
            log("managed channel not found (restore never creates one)")
            return None
        log("managed channel not found; creating a new private channel")
        result = await client(make_create_request(cfg.title, cfg.about))
        created = next((c for c in (getattr(result, "chats", None) or [])
                        if getattr(c, "broadcast", False) is True), None)
        if created is None:
            raise MirrorError("channel creation returned no broadcast channel")
        if getattr(created, "username", None):
            log("WARNING: newly created channel unexpectedly has a username (expected private); "
                "check its settings in Telegram")
        log("created private managed channel")
        return created
    if _title_of(best) != cfg.title:
        try:
            await client(make_title_request(best, cfg.title))
            log("managed channel found under a previous title; renamed to the configured title")
        except Exception:
            pass  # discovery by marker keeps working without the rename
    else:
        log("reusing existing private managed channel")
    return best


# --------------------------------------------------------------- mirroring

def message_info(msg):
    text = getattr(msg, "text", None) or getattr(msg, "message", "") or ""
    filename = None
    size = None
    doc = getattr(msg, "document", None)
    if doc is not None:
        size = getattr(doc, "size", None)
        for attr in getattr(doc, "attributes", None) or []:
            if hasattr(attr, "file_name"):
                filename = attr.file_name
                break
    return {"id": getattr(msg, "id", None), "text": text, "filename": filename, "size": size}


def _deadline(cfg):
    return getattr(cfg, "deadline", None)


async def _retry(factory, desc, cfg, log):
    """Retry transient failures with the server-demanded flood wait (never capped below it --
    retrying sooner would just burn attempts inside the same flood window), bounded by the
    caller's phase deadline when one is set."""
    attempt = 0
    while True:
        attempt += 1
        try:
            return await factory()
        except Exception as exc:  # CancelledError is BaseException and propagates untouched
            if attempt >= cfg.retries:
                raise
            if "Flood" in type(exc).__name__ and getattr(exc, "seconds", None):
                pause = int(exc.seconds)
            else:
                pause = min(2 ** attempt, 60)
            deadline = _deadline(cfg)
            if deadline is not None and time.monotonic() + pause > deadline:
                raise
            log(f"{desc}: attempt {attempt}/{cfg.retries} failed ({type(exc).__name__}); "
                f"retrying in {pause}s")
            await asyncio.sleep(pause)


async def list_channel(client, entity, cfg=None, log=None):
    async def collect():
        infos = []
        async for msg in client.iter_messages(entity, limit=5000):
            infos.append(message_info(msg))
        return infos
    if cfg is not None and log is not None:
        infos = await _retry(collect, "channel listing", cfg, log)
    else:
        infos = await collect()
    groups, index_ids = build_groups(infos)
    return groups, index_ids, infos


async def _delete_best_effort(client, entity, ids, log, what):
    if not ids:
        return
    try:
        for i in range(0, len(ids), DELETE_BATCH):
            await client.delete_messages(entity, list(ids[i:i + DELETE_BATCH]))
    except Exception as exc:
        log(f"WARNING: could not fully delete {what} ({type(exc).__name__}); "
            "retention on the next successful mirror will retry")


async def update_index(client, entity, cfg, groups, index_ids, log):
    complete = sorted((ts for ts, g in groups.items() if g["done_id"] is not None),
                      key=sort_key_ts, reverse=True)
    kept = [groups[ts] for ts in complete[:cfg.keep]]
    text = build_index(cfg, kept)
    if index_ids:
        index_id = index_ids[0]
        try:
            await client.edit_message(entity, index_id, text=text, parse_mode=None)
        except Exception as exc:
            log(f"WARNING: could not edit the INDEX message ({type(exc).__name__})")
            return
        if getattr(entity, "pinned_msg_id", None) != index_id:
            try:
                await client.pin_message(entity, index_id, notify=False)
            except Exception:
                pass  # an unpinned INDEX is still found by its marker next run
        return
    try:
        msg = await client.send_message(entity, text, parse_mode=None)
        try:
            await client.pin_message(entity, msg.id, notify=False)
        except Exception as exc:
            log(f"WARNING: INDEX message posted but pinning failed ({type(exc).__name__})")
    except Exception as exc:
        log(f"WARNING: could not post the INDEX message ({type(exc).__name__})")


def _group_matches(group, chunks):
    """A listed group is the staged checkpoint iff header+done exist and every part matches
    by number and byte size (count-only checks let a wrong part set slip through)."""
    if not group or group["done_id"] is None or group["header_id"] is None:
        return False
    if set(group["chunks"]) != {c["part"] for c in chunks}:
        return False
    return all(group["chunk_sizes"].get(c["part"]) == c["size"] for c in chunks)


def _ensure_deadline(cfg):
    if getattr(cfg, "deadline", None) is None and getattr(cfg, "budget_seconds", 0):
        cfg.deadline = time.monotonic() + cfg.budget_seconds


async def run_mirror(client, cfg, log):
    _ensure_deadline(cfg)
    chunks, done_path, done_sha = read_stage(cfg.stage_dir, cfg.ts)
    total = sum(c["size"] for c in chunks)
    entity = await ensure_channel(client, cfg, log)

    # Idempotency: a previous attempt may have uploaded everything but died before reporting.
    # If the complete group is already there (part-for-part), do not duplicate it -- just
    # retain/index. A stale partial/mismatched group for this ts is deleted first, so the
    # re-upload below never leaves two competing copies of the same checkpoint.
    groups, index_ids, _ = await list_channel(client, entity, cfg, log)
    existing = groups.get(cfg.ts)
    if _group_matches(existing, chunks):
        log(f"checkpoint {cfg.ts} is already mirrored completely; skipping re-upload")
        kept, delete_ids = retention_plan(groups, cfg.keep, cfg.ts)
        await _delete_best_effort(client, entity, delete_ids, log, "obsolete checkpoints")
        remaining = {ts: groups[ts] for ts in kept} if kept else groups
        await update_index(client, entity, cfg, remaining, index_ids, log)
        return {"chunks": len(chunks), "total_bytes": total, "already": True}
    if existing and existing["ids"]:
        log(f"checkpoint {cfg.ts}: removing stale partial copy before re-upload")
        await _delete_best_effort(client, entity, list(existing["ids"]), log,
                                  "stale partial checkpoint")

    uploaded_ids = []
    try:
        header = await _retry(lambda: client.send_message(
            entity, build_header(cfg, total, len(chunks), "uploading"), parse_mode=None),
            "header message", cfg, log)
        uploaded_ids.append(header.id)

        chunk_message_ids = {}
        for i, chunk in enumerate(chunks, 1):
            caption = build_chunk_caption(cfg, i, len(chunks), chunk["name"],
                                          chunk["size"], chunk["sha256"])
            msg = await _retry(lambda c=chunk, cap=caption: client.send_file(
                entity, c["path"], caption=cap, force_document=True, parse_mode=None),
                f"chunk {chunk['name']}", cfg, log)
            uploaded_ids.append(msg.id)
            chunk_message_ids[chunk["name"]] = msg.id
            log(f"checkpoint {cfg.ts}: chunk {i}/{len(chunks)} uploaded ({chunk['name']})")

        meta = {
            "format": 1,
            "marker": MARKER,
            "ts": cfg.ts,
            "created_utc": ts_to_iso(cfg.ts),
            "repo": cfg.repo,
            "release_tag": cfg.tag,
            "assets_prefix": f"state-{cfg.ts}.",
            "encryption": "openssl enc -aes-256-cbc -pbkdf2 -iter 200000 -salt, "
                          "passphrase = STATE_PASSPHRASE secret",
            "restore": "download chunks in name order plus .done, sha256sum -c .done, "
                       "decrypt with openssl enc -d (same flags), then untar with zstd -d",
            "total_bytes": total,
            "manifest": {"name": f"state-{cfg.ts}.done", "sha256": done_sha},
            "header_message_id": header.id,
            "chunks": [{"name": c["name"], "size": c["size"], "sha256": c["sha256"],
                        "message_id": chunk_message_ids[c["name"]]} for c in chunks],
            "workflow_run_url": cfg.run_url or None,
        }
        if getattr(cfg, "restore_key", ""):
            meta["manifest_hmac"] = _manifest_hmac(
                cfg.restore_key, cfg.ts, done_sha, [c["sha256"] for c in chunks])
        meta_path = Path(cfg.stage_dir) / f"state-{cfg.ts}.json"
        meta_path.write_text(json.dumps(meta, indent=2, ensure_ascii=False) + "\n", encoding="utf-8")
        meta_msg = await _retry(lambda: client.send_file(
            entity, str(meta_path),
            caption=f"🧾 checkpoint={cfg.ts}\nmetadata · state-{cfg.ts}.json",
            force_document=True, parse_mode=None), "metadata", cfg, log)
        uploaded_ids.append(meta_msg.id)

        done_msg = await _retry(lambda: client.send_file(
            entity, done_path,
            caption=f"✅ checkpoint={cfg.ts}\nmanifest (uploaded last) · state-{cfg.ts}.done\n"
                    f"sha256={done_sha}",
            force_document=True, parse_mode=None), "manifest", cfg, log)
        uploaded_ids.append(done_msg.id)

        try:
            await client.edit_message(
                entity, header.id,
                text=build_header(cfg, total, len(chunks), "complete",
                                  done_id=done_msg.id, meta_id=meta_msg.id),
                parse_mode=None)
        except Exception as exc:
            log(f"WARNING: header completion edit failed ({type(exc).__name__}); "
                "the .done manifest remains the completeness signal")

        # Verify from a fresh listing, exactly as a reader would see the channel.
        groups, index_ids, _ = await list_channel(client, entity, cfg, log)
        if not _group_matches(groups.get(cfg.ts), chunks):
            raise MirrorError(f"post-upload verification failed for checkpoint {cfg.ts}")
        log(f"checkpoint {cfg.ts} verified in channel ({len(chunks)} chunk(s), "
            f"{human_bytes(total)})")

        kept, delete_ids = retention_plan(groups, cfg.keep, cfg.ts)
        if cfg.ts not in kept:
            log(f"retention: checkpoint {cfg.ts} is outside the newest {cfg.keep} complete "
                "checkpoint(s) in the channel and is pruned with the rest")
        if delete_ids:
            log(f"retention: keeping newest {cfg.keep} complete checkpoint(s); "
                f"deleting {len(delete_ids)} message(s) of obsolete checkpoint(s)")
            await _delete_best_effort(client, entity, delete_ids, log, "obsolete checkpoints")
            groups = {ts: gr for ts, gr in groups.items() if ts in set(kept)}
        await update_index(client, entity, cfg, groups, index_ids, log)
        return {"chunks": len(chunks), "total_bytes": total, "already": False}
    except BaseException:
        # Roll back only this attempt's messages; without .done this group counted as
        # incomplete and the next successful mirror's retention removes leftovers anyway.
        # Uncancel + drop signal handlers so a second TERM/KILL-grace cannot interrupt the
        # shielded delete halfway (best effort: a hard KILL can still cut it short).
        if uploaded_ids:
            task = asyncio.current_task()
            if task is not None and hasattr(task, "uncancel"):
                task.uncancel()
            try:
                loop = asyncio.get_running_loop()
                for sig in (signal.SIGTERM, signal.SIGINT):
                    loop.remove_signal_handler(sig)
            except Exception:
                pass
            try:
                await asyncio.shield(_delete_best_effort(
                    client, entity, uploaded_ids, log, "failed mirror attempt"))
            except Exception:
                pass
        raise


def _newest_complete(groups, exclude=()):
    excluded = set(exclude or ())
    complete = sorted((ts for ts, g in groups.items()
                       if ts not in excluded and plausible_ts(ts)
                       and g["done_id"] is not None and g["header_id"] is not None and g["chunks"]),
                      key=sort_key_ts, reverse=True)
    return complete[0] if complete else None


async def _download_group(client, entity, group, ts, dest, cfg, log):
    """Download one checkpoint group into dest and verify it (manifest names + sha256 + HMAC
    when a restore key is configured). Raises MirrorError on any mismatch."""
    dest = Path(dest)
    dest.mkdir(parents=True, exist_ok=True)
    wanted = []  # (message_id, local filename)
    for part in sorted(group["chunks"]):
        wanted.append((group["chunks"][part], f"state-{ts}.enc.{part}"))
    if group["meta_id"] is not None:
        wanted.append((group["meta_id"], f"state-{ts}.json"))
    wanted.append((group["done_id"], f"state-{ts}.done"))
    got = await _retry(lambda: client.get_messages(entity, ids=[mid for mid, _n in wanted]),
                       "fetch checkpoint messages", cfg, log)
    messages = got if isinstance(got, (list, tuple)) else [got]
    by_id = {getattr(m, "id", None): m for m in messages if m is not None}
    for mid, name in wanted:
        msg = by_id.get(mid)
        if msg is None:
            raise MirrorError(f"Telegram checkpoint {ts}: message {mid} could not be fetched")
        await _retry(lambda m=msg, n=name: m.download_media(file=str(dest / n)),
                     f"download {name}", cfg, log)
        log(f"restore: downloaded {name}")

    done_path = dest / f"state-{ts}.done"
    expected = parse_manifest(done_path.read_text(encoding="utf-8", errors="replace"), ts)
    wanted_names = {name for _mid, name in wanted if CHUNK_RE.match(name)}
    if set(expected) != wanted_names:
        raise MirrorError(f"Telegram checkpoint {ts}: manifest does not match the channel group")
    for name, sha in expected.items():
        path = dest / name
        if not path.is_file() or _sha256_file(path) != sha:
            raise MirrorError(f"Telegram checkpoint {ts}: {name} fails its manifest sha256")

    if getattr(cfg, "restore_key", ""):
        # Fail closed: with a key configured, a checkpoint is only trustworthy when its
        # metadata carries a valid HMAC. Pre-HMAC groups are rejected here (the caller
        # falls back to GitHub; the next mirror rewrites them in the authenticated format).
        meta_path = dest / f"state-{ts}.json"
        if group["meta_id"] is None or not meta_path.is_file():
            raise MirrorError(f"Telegram checkpoint {ts}: authenticated metadata is missing")
        try:
            meta = json.loads(meta_path.read_text(encoding="utf-8"))
        except Exception:
            raise MirrorError(f"Telegram checkpoint {ts}: metadata is unreadable")
        mac = meta.get("manifest_hmac")
        if not mac:
            raise MirrorError(f"Telegram checkpoint {ts}: metadata has no manifest HMAC")
        want = _manifest_hmac(cfg.restore_key, ts, _sha256_file(done_path),
                              [expected[name] for name in sorted(expected)])
        if not hmac.compare_digest(str(mac), want):
            raise MirrorError(f"Telegram checkpoint {ts}: manifest HMAC verification failed")


async def run_restore_info(client, cfg, log):
    """Report the newest complete checkpoint ts in the managed channel (no downloads).

    Two-phase restore protocol: the caller compares this stamp with GitHub's newest and only
    then asks for the download (run_restore), so a boot whose GitHub copy is already current
    never pulls a second full copy from Telegram just to discard it."""
    entity = await ensure_channel(client, cfg, log, create=False)
    if entity is None:
        return None
    groups, _index_ids, _infos = await list_channel(client, entity, cfg, log)
    ts = _newest_complete(groups, exclude=getattr(cfg, "exclude_ts", ()))
    if ts is None:
        log("no complete checkpoint found in the Telegram channel")
        return None
    dest = Path(cfg.stage_dir)
    dest.mkdir(parents=True, exist_ok=True)
    (dest / "ts.txt").write_text(ts + "\n", encoding="utf-8")
    log(f"restore: newest complete Telegram checkpoint is {ts}")
    return ts


async def run_restore(client, cfg, log):
    """Download checkpoint cfg.ts (pre-selected by the caller) into cfg.stage_dir.

    Returns its ts, or None when there is no usable channel (a normal outcome: the caller
    falls back to GitHub). Downloads are verified against the checkpoint's own .done manifest
    before anything is handed back; a hash mismatch raises MirrorError so the caller can fall
    back instead of restoring corrupt chunks."""
    _ensure_deadline(cfg)
    entity = await ensure_channel(client, cfg, log, create=False)
    if entity is None:
        return None
    groups, _index_ids, _infos = await list_channel(client, entity, cfg, log)
    ts = cfg.ts
    if not plausible_ts(ts):
        raise MirrorError(f"Telegram checkpoint stamp {ts} is implausible; refusing it")
    group = groups.get(ts)
    if not group or group["done_id"] is None or group["header_id"] is None or not group["chunks"]:
        raise MirrorError(f"Telegram checkpoint {ts} is not complete in the channel")
    dest = Path(cfg.stage_dir)
    await _download_group(client, entity, group, ts, dest, cfg, log)
    (dest / "ts.txt").write_text(ts + "\n", encoding="utf-8")
    log(f"restore: Telegram checkpoint {ts} downloaded (verified against its manifest)")
    return ts


async def run_restore_select(client, cfg, log):
    """One-connection restore: download the newest complete Telegram checkpoint only when it
    is strictly newer than cfg.github_ts (empty = any candidate). Returns ts, or None when
    there is no candidate or GitHub is at least as new (nothing downloaded in that case).
    The candidate stamp is written to ts.txt before downloading so a failed attempt still
    tells the caller which checkpoint to exclude on the next try."""
    _ensure_deadline(cfg)
    entity = await ensure_channel(client, cfg, log, create=False)
    if entity is None:
        return None
    groups, _index_ids, _infos = await list_channel(client, entity, cfg, log)
    ts = _newest_complete(groups, exclude=getattr(cfg, "exclude_ts", ()))
    if ts is None:
        log("no complete checkpoint found in the Telegram channel")
        return None
    dest = Path(cfg.stage_dir)
    dest.mkdir(parents=True, exist_ok=True)
    (dest / "ts.txt").write_text(ts + "\n", encoding="utf-8")
    gh_ts = getattr(cfg, "github_ts", "") or ""
    if gh_ts and sort_key_ts(ts) <= sort_key_ts(gh_ts):
        log(f"restore: Telegram checkpoint {ts} is not newer than GitHub {gh_ts}")
        return None
    await _download_group(client, entity, groups[ts], ts, dest, cfg, log)
    log(f"restore: Telegram checkpoint {ts} downloaded (verified against its manifest)")
    return ts


async def run_mirror_check(client, cfg, log):
    """Preflight for the mirror: True iff checkpoint cfg.ts is already complete in the
    channel with exactly cfg.expect_parts ({part: size-or-None}). Downloads nothing."""
    _ensure_deadline(cfg)
    entity = await ensure_channel(client, cfg, log, create=False)
    if entity is None:
        return False
    groups, _index_ids, _infos = await list_channel(client, entity, cfg, log)
    group = groups.get(cfg.ts)
    if not group or group["done_id"] is None or group["header_id"] is None:
        return False
    expect = getattr(cfg, "expect_parts", {}) or {}
    if set(group["chunks"]) != set(expect):
        return False
    for part, size in expect.items():
        if size is not None and group["chunk_sizes"].get(part) != size:
            return False
    log(f"mirror-check: checkpoint {cfg.ts} is already mirrored completely")
    return True


# --------------------------------------------------------------- entry point

def load_config(env, mode="mirror"):
    api_hash = (env.get("TG_API_HASH") or "").strip()
    session_string = (env.get("TG_SESSION_STRING") or "").strip()
    if not api_hash:
        raise MirrorError("TG_API_HASH is not set")
    if not session_string:
        raise MirrorError("TG_SESSION_STRING is not set")
    ts = (env.get("TG_CHECKPOINT_TS") or "").strip()
    if mode in ("mirror", "restore", "mirror-check") and not ts.isdigit():
        raise MirrorError("TG_CHECKPOINT_TS is missing or not numeric")
    if mode in ("restore", "restore-info", "restore-select"):
        stage_dir = (env.get("TG_RESTORE_STAGE_DIR") or env.get("TG_STAGE_DIR") or "").strip()
    else:
        stage_dir = (env.get("TG_STAGE_DIR") or "").strip()
    if mode in ("mirror", "restore", "restore-info", "restore-select") and not stage_dir:
        raise MirrorError("staging directory is not set")
    repo = (env.get("TG_REPO_NAME") or env.get("GITHUB_REPOSITORY") or "").strip()
    tag = (env.get("TG_RELEASE_TAG") or env.get("STATE_TAG") or "terminal-state").strip()
    run_url = ""
    run_id = (env.get("GITHUB_RUN_ID") or "").strip()
    server = (env.get("GITHUB_SERVER_URL") or "https://github.com").strip().rstrip("/")
    if repo and run_id.isdigit():
        run_url = f"{server}/{repo}/actions/runs/{run_id}"
    budget_raw = (env.get("TG_BUDGET_SECONDS") or env.get("TG_MIRROR_TIMEOUT") or "").strip()
    try:
        budget = int(budget_raw) if budget_raw.isdigit() else 1200
    except ValueError:
        budget = 1200
    budget = budget if 0 <= budget <= 86400 else 1200
    passphrase = (env.get("STATE_PASSPHRASE") or "").rstrip("\r\n")
    restore_key = hashlib.sha256(passphrase.encode()).hexdigest() if passphrase else ""
    exclude_ts = tuple(p.strip() for p in (env.get("TG_RESTORE_EXCLUDE") or "").split(",")
                       if p.strip().isdigit())
    expect_parts = {}
    for item in (env.get("TG_EXPECT_SIZES") or "").split(","):
        item = item.strip()
        if ":" in item:
            part, _colon, size = item.partition(":")
            if part.isdigit() and size.isdigit():
                expect_parts[part] = int(size)
    if not expect_parts:
        for part in (env.get("TG_EXPECT_PARTS") or "").split(","):
            part = part.strip()
            if part.isdigit():
                expect_parts[part] = None
    cfg = Config(
        api_id=parse_api_id(env.get("TG_API_ID")),
        api_hash=api_hash,
        session_string=session_string,
        repo=repo,
        tag=tag,
        ts=ts,
        stage_dir=stage_dir,
        keep=parse_keep(env.get("TG_BACKUP_KEEP")),
        retries=parse_retries(env.get("TG_RETRIES")),
        title=default_title(repo, tag, env.get("TG_BACKUP_TITLE") or ""),
        about=channel_about(repo, tag),
        run_url=run_url,
        budget_seconds=budget,
        deadline=None,
        restore_key=restore_key,
        github_ts=(env.get("TG_GITHUB_TS") or "").strip(),
        exclude_ts=exclude_ts,
        expect_parts=expect_parts,
    )
    return cfg


async def _runner(cfg, log, mode="mirror"):
    client = make_client(cfg)
    try:
        await client.connect()
        if not await client.is_user_authorized():
            raise MirrorError("session is not authorized (TG_SESSION_STRING invalid or revoked)")
        if mode == "restore":
            return await run_restore(client, cfg, log)
        if mode == "restore-info":
            return await run_restore_info(client, cfg, log)
        if mode == "restore-select":
            return await run_restore_select(client, cfg, log)
        if mode == "mirror-check":
            return await run_mirror_check(client, cfg, log)
        return await run_mirror(client, cfg, log)
    finally:
        try:
            await client.disconnect()
        except Exception:
            pass


def main(argv=None):
    argv = list(sys.argv[1:] if argv is None else argv)
    mode = argv[0] if argv and argv[0] in (
        "mirror", "restore", "restore-info", "restore-select", "mirror-check") else "mirror"
    try:
        cfg = load_config(os.environ, mode=mode)
    except MirrorError as exc:
        env_secrets = [os.environ.get("TG_SESSION_STRING"), os.environ.get("TG_API_HASH"),
                       os.environ.get("TG_API_ID")]
        print(f"[telegram-backup] configuration error: {scrub(exc, env_secrets)}",
              file=sys.stderr)
        return 2
    log = make_log(cfg.secrets)
    loop = asyncio.new_event_loop()
    asyncio.set_event_loop(loop)
    task = loop.create_task(_runner(cfg, log, mode))
    for sig in (signal.SIGTERM, signal.SIGINT):
        try:
            loop.add_signal_handler(sig, task.cancel)
        except (NotImplementedError, RuntimeError):
            pass
    try:
        result = loop.run_until_complete(task)
    except asyncio.CancelledError:
        log("interrupted; any partial Telegram copy is rolled back")
        return 124
    except MirrorError as exc:
        log(f"mirror failed: {scrub(exc, cfg.secrets)}")
        return 1
    except Exception as exc:
        log(f"mirror failed ({type(exc).__name__}): {scrub(str(exc), cfg.secrets)[:300]}")
        return 1
    finally:
        loop.close()
    if mode == "mirror-check":
        return 0 if result else 4
    if mode in ("restore", "restore-info", "restore-select"):
        if result is None:
            log("restore: no Telegram checkpoint to use; GitHub remains the restore source")
            return 3
        return 0
    log(f"mirror complete: checkpoint {cfg.ts} ({result['chunks']} chunk(s), "
        f"{human_bytes(result['total_bytes'])})")
    return 0


if __name__ == "__main__":
    sys.exit(main())
