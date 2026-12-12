"""Minimal in-memory Telethon stand-in for terminal script tests.

Implements only the client surface telegram-backup.py / telegram-login.py use, with the same
shapes (async methods, iter_* returning async iterators, raw TL requests dispatched in
__call__). When FAKE_TG_STATE points at a file, the whole fake account state is dumped there on
every mutation so an end-to-end terminal.sh run can assert what the mirror did.
"""
import base64
import json
import os
from types import SimpleNamespace


class ChannelParticipantCreator:
    def __init__(self, user_id=42):
        self.user_id = user_id


class ChannelParticipantAdmin:
    def __init__(self, user_id=42):
        self.user_id = user_id
        self.admin_rights = object()


class ChannelParticipant:
    def __init__(self, user_id=42):
        self.user_id = user_id


class FakeChannel:
    def __init__(self, id, title, about="", broadcast=True, megagroup=False,
                 creator=True, username=None, role="creator"):
        self.id = id
        self.title = title
        self.about = about
        self.broadcast = broadcast
        self.megagroup = megagroup
        self.creator = creator
        self.username = username
        self.pinned_msg_id = None
        self.role = role  # creator | admin | member (what GetParticipantRequest reports)


class _Attr:
    def __init__(self, file_name):
        self.file_name = file_name


class _Doc:
    def __init__(self, size, file_name):
        self.size = size
        self.attributes = [_Attr(file_name)]


class FakeMessage:
    def __init__(self, id, text="", file_name=None, size=None, content=None):
        self.id = id
        self.text = text
        self.message = text
        self.document = _Doc(size, file_name) if file_name else None
        self._content = content

    async def download_media(self, file=None, **kwargs):
        data = self._content or b""
        if file:
            with open(file, "wb") as fh:
                fh.write(data)
            return str(file)
        return data


class TelegramClient:
    def __init__(self, *args, **kwargs):
        self._channels = []
        self._messages = {}  # channel id -> [FakeMessage]
        self._next_channel_id = 1000
        self._next_message_id = 1
        try:
            self.fail_send_file_times = int(os.environ.get("FAKE_TG_FAIL_SEND_FILE_TIMES") or 0)
        except ValueError:
            self.fail_send_file_times = 0
        self.unauthorized = os.environ.get("FAKE_TG_UNAUTHORIZED") == "1"
        self._load_state()

    def _load_state(self):
        path = os.environ.get("FAKE_TG_STATE")
        if not path or not os.path.exists(path):
            return
        try:
            with open(path, encoding="utf-8") as fh:
                data = json.load(fh)
        except Exception:
            return
        for ch in data.get("channels", []):
            chan = FakeChannel(ch["id"], ch["title"], ch.get("about", ""),
                               broadcast=ch.get("broadcast", True),
                               megagroup=ch.get("megagroup", False),
                               username=ch.get("username"))
            chan.pinned_msg_id = ch.get("pinned_msg_id")
            self._next_channel_id = max(self._next_channel_id, chan.id + 1)
            self.add_channel(chan)
        for m in data.get("messages", []):
            content = base64.b64decode(m["content_b64"]) if m.get("content_b64") else None
            msg = FakeMessage(m["id"], text=m.get("text", ""), file_name=m.get("filename"),
                              size=m.get("size"),
                              content=content if content is not None else
                              (b"x" * (m.get("size") or 0)) if m.get("filename") else None)
            self._messages.setdefault(m["channel_id"], []).append(msg)
            self._next_message_id = max(self._next_message_id, m["id"] + 1)

    # -- test helpers ------------------------------------------------------
    def add_channel(self, channel):
        self._channels.append(channel)
        self._messages.setdefault(channel.id, [])
        return channel

    def channel_messages(self, channel):
        return list(self._messages.get(channel.id, []))

    def _persist(self):
        path = os.environ.get("FAKE_TG_STATE")
        if not path:
            return
        data = {"channels": [], "messages": []}
        for ch in self._channels:
            data["channels"].append({
                "id": ch.id, "title": ch.title, "about": ch.about,
                "broadcast": ch.broadcast, "megagroup": ch.megagroup,
                "username": ch.username, "pinned_msg_id": ch.pinned_msg_id})
            for m in self._messages.get(ch.id, []):
                doc = m.document
                data["messages"].append({
                    "channel_id": ch.id, "id": m.id, "text": m.text,
                    "filename": doc.attributes[0].file_name if doc else None,
                    "size": doc.size if doc else None,
                    "content_b64": base64.b64encode(m._content).decode()
                    if m._content is not None else None})
        tmp = path + ".tmp"
        with open(tmp, "w", encoding="utf-8") as fh:
            json.dump(data, fh)
        os.replace(tmp, path)

    def _new_message(self, channel, text="", file_name=None, size=None, content=None):
        msg = FakeMessage(self._next_message_id, text=text, file_name=file_name, size=size,
                          content=content)
        self._next_message_id += 1
        self._messages.setdefault(channel.id, []).append(msg)
        self._persist()
        return msg

    def _find(self, channel, message):
        mid = message.id if hasattr(message, "id") else int(message)
        for m in self._messages.get(channel.id, []):
            if m.id == mid:
                return m
        raise KeyError(mid)

    # -- Telethon surface ----------------------------------------------------
    async def connect(self):
        return True

    async def disconnect(self):
        return True

    async def is_user_authorized(self):
        return not self.unauthorized

    def iter_dialogs(self, *args, **kwargs):
        async def gen():
            for ch in list(self._channels):
                # Real Telethon: Dialog.name is the entity display name (== title for channels).
                yield SimpleNamespace(entity=ch, name=ch.title)
        return gen()

    async def get_entity(self, entity):
        for ch in self._channels:
            if ch.id == getattr(entity, "id", None):
                return ch
        return entity

    def iter_messages(self, entity, limit=None, **kwargs):
        async def gen():
            msgs = list(reversed(self._messages.get(entity.id, [])))
            for m in (msgs[:limit] if limit else msgs):
                yield m
        return gen()

    async def __call__(self, request):
        name = type(request).__name__
        if name == "CreateChannelRequest":
            ch = FakeChannel(self._next_channel_id, request.title, request.about,
                             broadcast=True, megagroup=False, creator=True)
            self._next_channel_id += 1
            self.add_channel(ch)
            self._persist()
            return SimpleNamespace(chats=[ch])
        if name == "GetFullChannelRequest":
            ch = request.channel
            return SimpleNamespace(full_chat=SimpleNamespace(about=ch.about), chats=[ch])
        if name == "GetParticipantRequest":
            role = getattr(request.channel, "role", "creator")
            cls = {"creator": ChannelParticipantCreator,
                   "admin": ChannelParticipantAdmin}.get(role, ChannelParticipant)
            # Real shape: channels.ChannelParticipant wrapper around the participant object.
            return SimpleNamespace(participant=cls(), chats=[], users=[])
        if name == "EditTitleRequest":
            request.channel.title = request.title
            self._persist()
            return SimpleNamespace(chats=[request.channel])
        raise NotImplementedError(name)

    async def send_message(self, entity, message="", **kwargs):
        return self._new_message(entity, text=str(message))

    async def send_file(self, entity, file, **kwargs):
        if self.fail_send_file_times > 0:
            self.fail_send_file_times -= 1
            raise RuntimeError("injected upload failure")
        path = str(file)
        content = None
        if os.path.exists(path):
            with open(path, "rb") as fh:
                content = fh.read()
        size = len(content) if content is not None else 0
        return self._new_message(entity, text=kwargs.get("caption") or "",
                                 file_name=os.path.basename(path), size=size, content=content)

    async def edit_message(self, entity, message, text=None, **kwargs):
        msg = self._find(entity, message)
        if text is not None:
            msg.text = str(text)
            msg.message = msg.text
        self._persist()
        return msg

    async def pin_message(self, entity, message, **kwargs):
        msg = self._find(entity, message)
        entity.pinned_msg_id = msg.id
        self._persist()
        return msg

    async def delete_messages(self, entity, message_ids, **kwargs):
        ids = {m.id if hasattr(m, "id") else int(m) for m in message_ids}
        self._messages[entity.id] = [m for m in self._messages.get(entity.id, [])
                                     if m.id not in ids]
        self._persist()
        return []

    async def get_messages(self, entity, ids=None, **kwargs):
        if ids is None:
            return list(self._messages.get(entity.id, []))
        if isinstance(ids, (list, tuple)):
            found = []
            for mid in ids:
                try:
                    found.append(self._find(entity, mid))
                except KeyError:
                    found.append(None)
            return found
        try:
            return self._find(entity, ids)
        except KeyError:
            return None
