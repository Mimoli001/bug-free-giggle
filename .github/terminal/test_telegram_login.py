"""Tests for telegram-login.py: the one-shot loopback page against a fake Telethon client.

The load-bearing properties under test: the page token gates every route, phone/code/2FA drive
the same state machine as the real flow, the exported session sentinel appears *only* in the
operator's final page when automatic secret storage is unavailable, and it never reaches stdout.
Run: python3 -m unittest discover -s .github/terminal/tests
"""
import base64
import http.client
import importlib.util
import io
import json
import sys
import threading
import unittest
import urllib.parse
from contextlib import redirect_stderr, redirect_stdout
from pathlib import Path
from types import SimpleNamespace

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE / "fake_telethon"))
spec = importlib.util.spec_from_file_location(
    "telegram_login", HERE.parent / "telegram-login.py")
tg = importlib.util.module_from_spec(spec)
spec.loader.exec_module(tg)

from telethon.errors import (  # noqa: E402
    PasswordHashInvalidError, PhoneCodeInvalidError, SessionPasswordNeededError)

TOKEN = "t" * 32
PHONE = "+15551234567"
CODE = "12345"
PASSWORD = "correct-horse-battery"
SENTINEL = "FAKE-SESSION-STRING"


from telethon.errors import FloodWaitError  # noqa: E402


class FakeLoginClient:
    def __init__(self, needs_2fa=False):
        self.needs_2fa = needs_2fa
        self.sent_to = None
        self.send_count = 0
        self.flood_code_times = 0
        self.session = SimpleNamespace(save=lambda: SENTINEL)

    async def connect(self):
        return True

    async def disconnect(self):
        return True

    async def is_user_authorized(self):
        return True

    async def send_code_request(self, phone):
        self.sent_to = phone
        self.send_count += 1
        return SimpleNamespace(phone_code_hash="hash-1")

    async def sign_in(self, phone=None, code=None, phone_code_hash=None, password=None):
        if password is not None:
            if password == PASSWORD:
                return SimpleNamespace(id=42)
            raise PasswordHashInvalidError()
        if code == CODE and self.flood_code_times > 0:
            self.flood_code_times -= 1
            raise FloodWaitError(seconds=7)
        if code == CODE:
            if self.needs_2fa:
                raise SessionPasswordNeededError()
            return SimpleNamespace(id=42)
        raise PhoneCodeInvalidError()


class _Resp:
    def __init__(self, status, body=b""):
        self.status = status
        self._body = body

    def read(self):
        return self._body

    def __enter__(self):
        return self

    def __exit__(self, *a):
        return False


class FakeGitHubOpener:
    """Records secret-API calls; the first token gets 403, the second succeeds."""

    def __init__(self):
        self.calls = []

    def open(self, req, timeout=None):
        payload = json.loads(req.data.decode()) if req.data else None
        self.calls.append({"url": req.full_url, "method": req.get_method(),
                           "auth": req.get_header("Authorization"), "payload": payload})
        if req.get_method() == "GET":
            body = json.dumps({"key_id": "kid-1",
                               "key": base64.b64encode(b"k" * 32).decode()}).encode()
            return _Resp(200, body) if req.get_header("Authorization") == "Bearer good" \
                else _Resp(403, b'{"message":"Bad credentials"}')
        return _Resp(201, b"") if req.get_header("Authorization") == "Bearer good" \
            else _Resp(403, b'{"message":"Resource not accessible"}')


class AutoSetSecretTests(unittest.TestCase):
    def test_stores_encrypted_secret_with_working_token(self):
        opener = FakeGitHubOpener()
        ok = tg.try_set_session_secret(
            SENTINEL, "owner/repo", "TG_SESSION_STRING", ["bad", "good"],
            opener=opener, encryptor=lambda data, key: b"cipher:" + data)
        self.assertTrue(ok)
        put = opener.calls[-1]
        self.assertEqual(put["method"], "PUT")
        self.assertTrue(put["url"].endswith("/actions/secrets/TG_SESSION_STRING"))
        self.assertEqual(base64.b64decode(put["payload"]["encrypted_value"]),
                         b"cipher:" + SENTINEL.encode())

    def test_all_tokens_rejected_returns_false(self):
        opener = FakeGitHubOpener()
        ok = tg.try_set_session_secret(SENTINEL, "owner/repo", "TG_SESSION_STRING", ["bad"],
                                       opener=opener, encryptor=lambda d, k: b"x")
        self.assertFalse(ok)


class LoginFlowTests(unittest.TestCase):
    def start_server(self, fake_client):
        manager = tg.TelethonLoginManager(lambda: fake_client)
        server = tg.LoginServer(("127.0.0.1", 0), manager, TOKEN, "owner/repo",
                                "TG_SESSION_STRING", [])
        thread = threading.Thread(target=server.serve_forever,
                                  kwargs={"poll_interval": 0.05}, daemon=True)
        thread.start()
        self.addCleanup(server.shutdown)
        self.addCleanup(server.server_close)
        self.port = server.server_address[1]
        self.cookie = None
        return server

    def req(self, method, path, form=None, token=True):
        body = urllib.parse.urlencode(form or {}).encode() if method == "POST" else None
        headers = {}
        if body:
            headers["Content-Type"] = "application/x-www-form-urlencoded"
        if self.cookie:
            headers["Cookie"] = self.cookie
        conn = http.client.HTTPConnection("127.0.0.1", self.port, timeout=10)
        conn.request(method, path, body=body, headers=headers)
        resp = conn.getresponse()
        text = resp.read().decode("utf-8")
        set_cookie = resp.getheader("Set-Cookie")
        if set_cookie:
            self.cookie = set_cookie.split(";")[0]
        conn.close()
        return resp.status, text

    def login(self, needs_2fa, auto_saved):
        fake = FakeLoginClient(needs_2fa=needs_2fa)
        server = self.start_server(fake)
        captured = {}

        def fake_autoset(session, repo, name, tokens):
            captured["session"] = session
            return auto_saved

        orig = tg.try_set_session_secret
        tg.try_set_session_secret = fake_autoset
        self.addCleanup(setattr, tg, "try_set_session_secret", orig)
        out = io.StringIO()
        with redirect_stdout(out), redirect_stderr(io.StringIO()):
            status, page = self.req("GET", f"/?k={TOKEN}")
            self.assertEqual(status, 200)  # served directly: no redirect that depends on a cookie
            status, page = self.req("GET", "/")
            self.assertEqual(status, 200)
            status, page = self.req("POST", "/start",
                                    {"k": TOKEN, "phone": PHONE})
            self.assertEqual(status, 200)
            self.assertEqual(fake.sent_to, PHONE)
            status, page = self.req("POST", "/verify", {"k": TOKEN, "code": "00000"})
            self.assertIn("کد تأیید اشتباه", page)  # wrong code stays on the code step
            status, page = self.req("POST", "/verify", {"k": TOKEN, "code": CODE})
            if needs_2fa:
                self.assertIn("رمز دومرحله‌ای", page)
                status, page = self.req("POST", "/password",
                                        {"k": TOKEN, "password": "wrong"})
                self.assertIn("رمز دومرحله‌ای اشتباه", page)
                status, page = self.req("POST", "/password",
                                        {"k": TOKEN, "password": PASSWORD})
            self.assertEqual(status, 200)
        return page, out.getvalue(), captured, server

    def test_code_only_flow_auto_saved_hides_session_everywhere(self):
        page, stdout, captured, server = self.login(needs_2fa=False, auto_saved=True)
        self.assertEqual(captured.get("session"), SENTINEL)
        self.assertNotIn(SENTINEL, page)          # auto-saved: never shown to anyone
        self.assertIn("ذخیره شد", page)
        for leak in (SENTINEL, PHONE, CODE):
            self.assertNotIn(leak, stdout)
        self.assertTrue(server.succeeded)

    def test_2fa_flow_shows_session_only_in_browser_when_autosave_fails(self):
        page, stdout, captured, server = self.login(needs_2fa=True, auto_saved=False)
        self.assertEqual(captured.get("session"), SENTINEL)
        self.assertIn(SENTINEL, page)             # the one manual-copy display
        for leak in (SENTINEL, PHONE, CODE, PASSWORD, "wrong", TOKEN):
            self.assertNotIn(leak, stdout)
        self.assertTrue(server.succeeded)

    def test_start_guard_cookie_only_post_and_nonascii_token(self):
        fake = FakeLoginClient()
        self.start_server(fake)
        with redirect_stdout(io.StringIO()), redirect_stderr(io.StringIO()):
            status, _ = self.req("GET", f"/?k={TOKEN}")
            self.assertEqual(status, 200)
            status, _ = self.req("POST", "/start", {"phone": PHONE})  # cookie only, no k
            self.assertEqual(status, 403)
            self.assertIsNone(fake.sent_to)
            status, page = self.req("POST", "/start", {"k": TOKEN, "phone": PHONE})
            self.assertEqual(status, 200)
            self.assertEqual(fake.send_count, 1)
            # A second /start mid-flow must not send another code or switch numbers.
            status, page = self.req("POST", "/start", {"k": TOKEN, "phone": "+19998887777"})
            self.assertEqual(status, 200)
            self.assertEqual(fake.send_count, 1)
            self.assertEqual(fake.sent_to, PHONE)
            status, _ = self.req("GET", "/?k=%C3%A9%C3%A9%C3%A9")  # non-ASCII token value
            self.assertEqual(status, 403)

    def test_flood_waits_do_not_burn_code_attempts(self):
        fake = FakeLoginClient()
        fake.flood_code_times = 5  # == MAX_CODE_ATTEMPTS: would lock out if floods counted
        self.login_with_fake(fake)

    def login_with_fake(self, fake):
        self.start_server(fake)
        orig = tg.try_set_session_secret
        tg.try_set_session_secret = lambda *a, **k: True
        self.addCleanup(setattr, tg, "try_set_session_secret", orig)
        with redirect_stdout(io.StringIO()), redirect_stderr(io.StringIO()):
            self.req("GET", f"/?k={TOKEN}")
            self.req("POST", "/start", {"k": TOKEN, "phone": PHONE})
            for _ in range(fake.flood_code_times + 1):
                status, page = self.req("POST", "/verify", {"k": TOKEN, "code": CODE})
                self.assertEqual(status, 200)
            self.assertIn("ذخیره شد", page)

    def test_token_gates_every_route(self):
        fake = FakeLoginClient()
        self.start_server(fake)
        with redirect_stdout(io.StringIO()), redirect_stderr(io.StringIO()):
            status, _ = self.req("GET", "/")
            self.assertEqual(status, 403)
            status, _ = self.req("POST", "/start", {"phone": PHONE})
            self.assertEqual(status, 403)
            self.assertIsNone(fake.sent_to)  # unauthenticated requests never reach Telethon
            status, _ = self.req("GET", "/?k=wrong-token-value-000000000")
            self.assertEqual(status, 403)


if __name__ == "__main__":
    unittest.main()
