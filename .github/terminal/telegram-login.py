#!/usr/bin/env python3
"""One-shot Telegram user-login page used by the telegram-login workflow.

The web page is served on loopback only and exposed through a short-lived Cloudflare quick
tunnel by the workflow; every request needs the workflow-generated one-time token (query, cookie,
or form field), and request logging is disabled entirely because URLs carry that token. The
operator enters their phone number, then the Telegram confirmation code, then (only when the
account has two-step verification) the 2FA password. All three exist only in this process's
memory and in the operator's own browser: nothing of value is ever printed, in logs or anywhere
else in the workflow.

On success the Telethon StringSession is either stored directly as the TG_SESSION_STRING
repository secret (GitHub secrets API, sealed-box encrypted, tried with GH_SECRETS_PAT, then
GIT_PAT, then GITHUB_TOKEN -- only a token holding Secrets write permission can succeed), or,
when no candidate token is accepted, shown once in the operator's browser for manual entry.
The server exits right after reporting the outcome.
"""
import argparse
import asyncio
import base64
import concurrent.futures
import html
import json
import logging
import os
import re
import secrets as secrets_mod
import sys
import threading
import time
import urllib.error
import urllib.parse
import urllib.request
from http.cookies import SimpleCookie
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

try:
    from telethon import TelegramClient
    from telethon.sessions import StringSession
except Exception:  # unit tests inject a fake client factory instead
    TelegramClient = None
    StringSession = None

# Telethon logs request reprs (phone numbers) to stderr; nothing sensitive may ride that channel.
logging.getLogger("telethon").disabled = True

PHONE_RE = re.compile(r"^\+[0-9]{7,15}$")
CODE_RE = re.compile(r"^[0-9]{4,8}$")
MAX_CODE_ATTEMPTS = 5
MAX_PASSWORD_ATTEMPTS = 5
MAX_CODE_SENDS = 5  # total codes sent per page session (start + resends share one budget)
RESEND_COOLDOWN = 60
MAX_BODY = 8192


def log(msg):
    # Callers pass only generic milestones -- never phone/code/password/session/token values.
    print(f"[telegram-login] {msg}", flush=True)


def mask_phone(phone):
    digits = re.sub(r"\D", "", phone or "")
    if len(digits) <= 4:
        return "***"
    return "+" + ("*" * max(1, len(digits) - 4)) + digits[-4:]


# --------------------------------------------------------------- Telethon driver (own loop thread)

class TelethonLoginManager:
    """Owns the Telethon client on a dedicated event-loop thread; the HTTP handlers call the
    synchronous wrappers. Telethon clients are loop-bound, so every operation is submitted to
    that one loop instead of creating throwaway clients per request."""

    def __init__(self, client_factory):
        self._factory = client_factory
        self._client = None
        self._loop = None
        self._ready = threading.Event()
        self._submit_lock = threading.Lock()
        self._thread = threading.Thread(target=self._loop_main, name="tg-login-loop", daemon=True)
        self._thread.start()
        self._ready.wait(timeout=10)

    def _loop_main(self):
        loop = asyncio.new_event_loop()
        asyncio.set_event_loop(loop)
        self._loop = loop
        self._ready.set()
        loop.run_forever()

    def _submit(self, coro, timeout=180):
        # Serialize every operation: a double-clicked submit must queue, never run two
        # sign-in coroutines against the one client at once. On timeout, cancel the work
        # instead of letting it complete invisibly behind a retry.
        with self._submit_lock:
            fut = asyncio.run_coroutine_threadsafe(coro, self._loop)
            try:
                return fut.result(timeout=timeout)
            except concurrent.futures.TimeoutError:
                fut.cancel()
                raise

    async def _ensure_client(self):
        if self._client is None:
            self._client = self._factory()
        await self._client.connect()
        return self._client

    async def _start(self, phone):
        client = await self._ensure_client()
        sent = await client.send_code_request(phone)
        return sent.phone_code_hash

    async def _verify(self, phone, code, phone_code_hash):
        client = await self._ensure_client()
        return await client.sign_in(phone=phone, code=code, phone_code_hash=phone_code_hash)

    async def _password(self, password):
        client = await self._ensure_client()
        return await client.sign_in(password=password)

    async def _export_session(self):
        client = await self._ensure_client()
        if not await client.is_user_authorized():
            await client.disconnect()
            self._client = None
            raise RuntimeError("client is not authorized after sign-in")
        session_string = client.session.save()
        await client.disconnect()
        self._client = None
        return session_string

    async def _close(self):
        if self._client is not None:
            try:
                await self._client.disconnect()
            except Exception:
                pass
            self._client = None

    def start(self, phone):
        return self._submit(self._start(phone))

    def verify(self, phone, code, phone_code_hash):
        return self._submit(self._verify(phone, code, phone_code_hash))

    def password(self, password):
        return self._submit(self._password(password))

    def export_session(self):
        return self._submit(self._export_session())

    def close(self):
        try:
            if self._thread.is_alive():
                self._submit(self._close(), timeout=30)
        except Exception:
            pass


def make_client():
    if TelegramClient is None or StringSession is None:
        raise RuntimeError("telethon is not installed in this environment")
    api_id = int((os.environ.get("TG_API_ID") or "").strip())
    api_hash = (os.environ.get("TG_API_HASH") or "").strip()
    return TelegramClient(StringSession(), api_id, api_hash, flood_sleep_threshold=120,
                          device_model="bug-free-giggle telegram-login")


# --------------------------------------------------------------- automatic secret storage

def _sealed_box_encrypt(data, public_key_bytes):
    from nacl.public import PublicKey, SealedBox
    return SealedBox(PublicKey(public_key_bytes)).encrypt(data)


def _github_request(opener, method, url, token, payload=None):
    data = json.dumps(payload).encode() if payload is not None else None
    req = urllib.request.Request(url, data=data, method=method, headers={
        "Authorization": f"Bearer {token}",
        "Accept": "application/vnd.github+json",
        "X-GitHub-Api-Version": "2022-11-28",
        "Content-Type": "application/json",
    })
    try:
        with opener.open(req, timeout=15) as resp:
            status = getattr(resp, "status", 200) or 200
            body = resp.read() if hasattr(resp, "read") else b""
    except urllib.error.HTTPError as exc:
        return exc.code, {}
    try:
        return status, json.loads(body.decode() or "{}") if body else {}
    except Exception:
        return status, {}


def try_set_session_secret(session_string, repo, secret_name, tokens,
                           opener=None, encryptor=None):
    """Best-effort: store the session as a repository secret. Returns True only on a 2xx from
    the create-or-update endpoint. Response bodies are never surfaced (and the encrypted value
    is never printed either) -- callers learn only success/failure."""
    if not repo or not session_string:
        return False
    opener = opener or urllib.request.build_opener()
    encryptor = encryptor or _sealed_box_encrypt
    seen = set()
    deadline = time.monotonic() + 60  # never let storage attempts hang the final page
    for token in tokens:
        token = (token or "").strip()
        if not token or token in seen or time.monotonic() > deadline:
            continue
        seen.add(token)
        try:
            status, pub = _github_request(
                opener, "GET",
                f"https://api.github.com/repos/{repo}/actions/secrets/public-key", token)
            if status != 200 or not pub.get("key") or not pub.get("key_id"):
                continue
            encrypted = encryptor(session_string.encode(),
                                  base64.b64decode(pub["key"]))
            payload = {"encrypted_value": base64.b64encode(encrypted).decode(),
                       "key_id": pub["key_id"]}
            status, _ = _github_request(
                opener, "PUT",
                f"https://api.github.com/repos/{repo}/actions/secrets/{secret_name}",
                token, payload)
            if 200 <= status < 300:
                return True
        except Exception:
            continue
    return False


# --------------------------------------------------------------- web page

CSS = """
body{font-family:Tahoma,Arial,sans-serif;direction:rtl;background:#0f172a;color:#e2e8f0;
margin:0;display:flex;min-height:100vh;align-items:center;justify-content:center}
.card{background:#1e293b;border-radius:12px;padding:28px;max-width:440px;width:92%}
h1{font-size:20px;margin:0 0 8px} p{font-size:14px;line-height:1.9;color:#cbd5e1}
label{display:block;font-size:13px;margin:14px 0 6px;color:#94a3b8}
input{width:100%;box-sizing:border-box;padding:10px;border-radius:8px;border:1px solid #475569;
background:#0f172a;color:#f1f5f9;direction:ltr;text-align:left;font-size:16px}
button{width:100%;margin-top:18px;padding:11px;border:0;border-radius:8px;background:#2563eb;
color:#fff;font-size:15px;cursor:pointer}
.err{background:#450a0a;color:#fecaca;border-radius:8px;padding:10px 12px;font-size:13px;line-height:1.8}
.ok{background:#052e16;color:#bbf7d0;border-radius:8px;padding:10px 12px;font-size:13px;line-height:1.8}
textarea{width:100%;box-sizing:border-box;height:110px;direction:ltr;text-align:left;
background:#0f172a;color:#f1f5f9;border:1px solid #475569;border-radius:8px;padding:8px;
font-size:11px;word-break:break-all}
.small{font-size:12px;color:#94a3b8}.warn{background:#451a03;color:#fed7aa;border-radius:8px;
padding:10px 12px;font-size:13px;line-height:1.8}
"""

ERRORS = {
    "phone": "شماره نامعتبر است. شماره را با فرمت بین‌المللی و با + وارد کنید (مثلاً +98...).",
    "code": "کد تأیید اشتباه است؛ کد جدیدی که تلگرام فرستاده را وارد کنید.",
    "expired": "کد تأیید منقضی شده است؛ از اول شماره را وارد کنید تا کد جدید ارسال شود.",
    "password": "رمز دومرحله‌ای اشتباه است؛ دوباره تلاش کنید.",
    "flood": "تلگرام تعداد تلاش را زیاد می‌داند؛ کمی صبر کنید و دوباره تلاش کنید.",
    "generic": "خطایی رخ داد؛ دوباره تلاش کنید.",
    "attempts": "تعداد تلاش‌های ناموفق تمام شد. این صفحه بسته می‌شود؛ اکشن را دوباره اجرا کنید.",
}


def page(title, inner):
    return ("<!doctype html><html lang=\"fa\" dir=\"rtl\"><head><meta charset=\"utf-8\">"
            "<meta name=\"viewport\" content=\"width=device-width,initial-scale=1\">"
            f"<title>{html.escape(title)}</title><style>{CSS}</style></head>"
            f"<body><div class=\"card\">{inner}</div></body></html>")


def _err(key):
    return f"<div class=\"err\">{ERRORS[key]}</div>" if key else ""


def phone_page(token, error=None):
    return page("ورود به تلگرام", f"""
<h1>ورود به حساب تلگرام</h1>
<p>شماره موبایل‌تان را با فرمت بین‌المللی وارد کنید. تلگرام یک کد تأیید برایتان می‌فرستد.</p>
{_err(error)}
<form method="post" action="/start">
<input type="hidden" name="k" value="{html.escape(token, quote=True)}">
<label>شماره موبایل</label>
<input name="phone" inputmode="tel" autocomplete="tel" placeholder="+98xxxxxxxxxx" required>
<button type="submit">ارسال کد تأیید</button></form>
<p class="small">این صفحه موقت است و فقط با لینک محرمانه‌ای که دریافت کرده‌اید باز می‌شود.
هیچ‌چیز در لاگ‌های اکشن چاپ نمی‌شود.</p>""")


def code_page(token, masked_phone, error=None, resend_after=0):
    return page("کد تأیید", f"""
<h1>کد تأیید را وارد کنید</h1>
<p>کد برای شماره <bdi>{html.escape(masked_phone)}</bdi> ارسال شد.</p>
{_err(error)}
<form method="post" action="/verify">
<input type="hidden" name="k" value="{html.escape(token, quote=True)}">
<label>کد تأیید</label>
<input name="code" inputmode="numeric" autocomplete="one-time-code" required>
<button type="submit">تأیید کد</button></form>
<form method="post" action="/resend">
<input type="hidden" name="k" value="{html.escape(token, quote=True)}">
<button type="submit">ارسال دوباره کد</button></form>
<p class="small">ارسال دوباره، {resend_after} ثانیه دیگر مجاز است.</p>""")


def password_page(token, error=None):
    return page("رمز دومرحله‌ای", f"""
<h1>رمز دومرحله‌ای حساب</h1>
<p>حساب شما رمز دومرحله‌ای دارد؛ آن را وارد کنید.</p>
{_err(error)}
<form method="post" action="/password">
<input type="hidden" name="k" value="{html.escape(token, quote=True)}">
<label>رمز دومرحله‌ای</label>
<input name="password" type="password" autocomplete="current-password" required>
<button type="submit">ورود</button></form>""")


def done_page(auto_saved, session_string=None, secret_name="TG_SESSION_STRING"):
    if auto_saved:
        inner = f"""
<h1>ورود انجام شد</h1>
<div class="ok">نشست تلگرام با موفقیت به‌عنوان Secret با نام {html.escape(secret_name)}
ذخیره شد. این صفحه بسته می‌شود و اکشن تمام می‌شود.</div>
<p class="small">مقدار Secret به دلایل امنیتی نمایش یا چاپ نمی‌شود.</p>"""
    else:
        inner = f"""
<h1>ورود انجام شد — یک گام دستی مانده</h1>
<div class="warn">ذخیره خودکار Secret ممکن نشد (توکن اکشن مجوز Secrets ندارد).
مقدار زیر نشست تلگرام شماست؛ آن را کپی کنید و در گیت‌هاب، بخش Settings ← Secrets and
variables ← Actions، با نام <bdi>{html.escape(secret_name)}</bdi> ذخیره کنید:</div>
<p><textarea readonly>{html.escape(session_string or "")}</textarea></p>
<p class="small">این مقدار معادل رمز عبور حساب است و فقط همین یک‌بار، فقط به شما نمایش داده
می‌شود. در جای امن نگه دارید و در لاگ/چت عمومی نفرستید.</p>"""
    return page("تمام شد", inner)


def failed_page(error_key):
    return page("ناموفق", f"<h1>ورود کامل نشد</h1>{_err(error_key)}")


class LoginServer(ThreadingHTTPServer):
    daemon_threads = True

    def __init__(self, address, manager, page_token, repo, secret_name, token_candidates):
        super().__init__(address, _Handler)
        self.manager = manager
        self.page_token = page_token
        self.repo = repo
        self.secret_name = secret_name
        self.token_candidates = token_candidates
        self.lock = threading.Lock()
        self.state = {"step": "phone", "phone": None, "phone_code_hash": None,
                      "code_attempts": 0, "password_attempts": 0, "resend_at": 0.0, "sends": 0}
        self.succeeded = False
        self.finished = False

    def handle_error(self, request, client_address):
        # Tracebacks could echo request data; the page token and form values must never reach logs.
        log("request handler error (details suppressed)")


class _Handler(BaseHTTPRequestHandler):
    server_version = "tglogin"
    protocol_version = "HTTP/1.0"

    # -- plumbing ---------------------------------------------------------
    def log_message(self, fmt, *args):  # access log would contain the URL token: never log
        pass

    def _send(self, body, status=200, cookie_token=None):
        data = body.encode("utf-8")
        self.send_response(status)
        self.send_header("Content-Type", "text/html; charset=utf-8")
        self.send_header("Cache-Control", "no-store")
        self.send_header("Content-Security-Policy",
                         "default-src 'none'; style-src 'unsafe-inline'; form-action 'self'; "
                         "base-uri 'none'")
        self.send_header("Referrer-Policy", "no-referrer")
        self.send_header("X-Content-Type-Options", "nosniff")
        if cookie_token:
            self.send_header("Set-Cookie",
                             f"tglogin={cookie_token}; HttpOnly; Secure; SameSite=Strict; Path=/")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def _presented_token(self, query, form=None, allow_cookie=True):
        form = form or {}
        for candidate in (query.get("k", [None])[0], form.get("k", [None])[0]):
            if candidate:
                return candidate
        if not allow_cookie:
            return None  # POSTs must carry the token explicitly; cookie alone is not CSRF proof
        raw_cookie = self.headers.get("Cookie") or ""
        try:
            parsed = SimpleCookie(raw_cookie)
            if "tglogin" in parsed:
                return parsed["tglogin"].value
        except Exception:
            pass
        return None

    def _authorized(self, query, form=None, allow_cookie=True):
        presented = self._presented_token(query, form, allow_cookie=allow_cookie)
        # Encode before comparing: compare_digest rejects non-ASCII str inputs with TypeError.
        return bool(presented) and secrets_mod.compare_digest(
            str(presented).encode("utf-8", "replace"),
            self.server.page_token.encode("utf-8"))

    def _read_form(self):
        try:
            length = int(self.headers.get("Content-Length") or 0)
        except ValueError:
            length = 0
        if length < 0 or length > MAX_BODY:
            return None
        raw = self.rfile.read(length) if length else b""
        return urllib.parse.parse_qs(raw.decode("utf-8", "replace"))

    def _finish_after_response(self, succeeded):
        self.server.succeeded = succeeded
        self.server.finished = True
        threading.Thread(target=self.server.shutdown, name="tg-login-shutdown",
                         daemon=True).start()

    def _fail_terminal(self, error_key):
        with self.server.lock:
            self.server.state["step"] = "failed"
        self._send(failed_page(error_key))
        self._finish_after_response(False)

    @staticmethod
    def _error_key(exc):
        name = type(exc).__name__
        mapping = {
            "PhoneCodeInvalidError": "code",
            "PhoneCodeExpiredError": "expired",
            "PasswordHashInvalidError": "password",
            "SessionPasswordNeededError": "password",
            "PhoneNumberInvalidError": "phone",
        }
        if name in mapping:
            return mapping[name]
        if "Flood" in name:
            return "flood"
        return "generic"

    # -- routes ------------------------------------------------------------
    def setup(self):
        super().setup()
        try:
            self.request.settimeout(30)  # a slow-loris client must not pin a handler thread
        except Exception:
            pass

    def _redirect_clean(self):
        """302 to / after a token-in-URL GET, so ?k= leaves the address bar/history at once."""
        self.send_response(302)
        self.send_header("Location", "/")
        self.send_header("Cache-Control", "no-store")
        self.send_header("Set-Cookie",
                         f"tglogin={self.server.page_token}; HttpOnly; Secure; "
                         "SameSite=Strict; Path=/")
        self.send_header("Content-Length", "0")
        self.end_headers()

    def do_GET(self):
        try:
            parsed = urllib.parse.urlparse(self.path)
            query = urllib.parse.parse_qs(parsed.query)
            if not self._authorized(query):
                self._send(page("دسترسی", "<h1>دسترسی نامعتبر است</h1>"
                                        "<p>این صفحه فقط با لینک محرمانه یک‌بارمصرف اکشن باز می‌شود.</p>"),
                           status=403)
                return
            if query.get("k"):
                self._redirect_clean()
                return
            cookie = None
            with self.server.lock:
                step = self.server.state["step"]
                masked = mask_phone(self.server.state.get("phone") or "")
                resend_after = max(0, int(self.server.state.get("resend_at", 0) - time.monotonic()))
            if step == "phone":
                self._send(phone_page(self.server.page_token), cookie_token=cookie)
            elif step == "code":
                self._send(code_page(self.server.page_token, masked,
                                     resend_after=resend_after), cookie_token=cookie)
            elif step == "password":
                self._send(password_page(self.server.page_token), cookie_token=cookie)
            elif step == "done":
                self._send(page("تمام شد", "<h1>ورود انجام شد</h1>"), cookie_token=cookie)
            else:
                self._send(failed_page("generic"), cookie_token=cookie)
        except (BrokenPipeError, ConnectionResetError):
            pass
        except Exception:
            self._safe_500()

    def do_POST(self):
        try:
            parsed = urllib.parse.urlparse(self.path)
            query = urllib.parse.parse_qs(parsed.query)
            form = self._read_form()
            if form is None:
                self._send(page("درخواست", "<h1>درخواست نامعتبر است</h1>"), status=413)
                return
            if not self._authorized(query, form, allow_cookie=False):
                self._send(page("دسترسی", "<h1>دسترسی نامعتبر است</h1>"), status=403)
                return
            route = parsed.path.rstrip("/") or "/"
            if route == "/start":
                self._start(form)
            elif route == "/verify":
                self._verify(form)
            elif route == "/password":
                self._password(form)
            elif route == "/resend":
                self._resend(form)
            else:
                self._send(page("یافت نشد", "<h1>صفحه یافت نشد</h1>"), status=404)
        except (BrokenPipeError, ConnectionResetError):
            pass
        except Exception:
            self._safe_500()

    def _safe_500(self):
        try:
            self._send(page("خطا", f"<h1>خطایی رخ داد</h1>{_err('generic')}"), status=500)
        except Exception:
            pass

    # -- steps ---------------------------------------------------------------
    def _render_current(self):
        with self.server.lock:
            step = self.server.state["step"]
            masked = mask_phone(self.server.state.get("phone") or "")
        if step == "code":
            self._send(code_page(self.server.page_token, masked, resend_after=RESEND_COOLDOWN))
        elif step == "password":
            self._send(password_page(self.server.page_token))
        else:
            self._send(phone_page(self.server.page_token))

    def _start(self, form):
        with self.server.lock:
            step = self.server.state["step"]
            sends = self.server.state.get("sends", 0)
            cooldown_left = self.server.state.get("resend_at", 0) - time.monotonic()
        if step != "phone":
            self._render_current()  # never restart a flow mid-flight (code-send spam/reset)
            return
        if sends >= MAX_CODE_SENDS:
            self._fail_terminal("attempts")
            return
        if cooldown_left > 0:
            self._send(phone_page(self.server.page_token, "flood"))
            return
        phone = re.sub(r"[\s\-()]", "", form.get("phone", [""])[0] or "")
        if not PHONE_RE.match(phone):
            self._send(phone_page(self.server.page_token, "phone"))
            return
        try:
            phone_code_hash = self.server.manager.start(phone)
        except Exception as exc:
            self._send(phone_page(self.server.page_token, self._error_key(exc)))
            return
        with self.server.lock:
            self.server.state.update(step="code", phone=phone,
                                     phone_code_hash=phone_code_hash, code_attempts=0,
                                     sends=self.server.state.get("sends", 0) + 1,
                                     resend_at=time.monotonic() + RESEND_COOLDOWN)
        log("confirmation code requested")
        self._send(code_page(self.server.page_token, mask_phone(phone),
                             resend_after=RESEND_COOLDOWN))

    def _resend(self, form):
        with self.server.lock:
            state = dict(self.server.state)
        if state["step"] != "code" or not state.get("phone"):
            self._send(phone_page(self.server.page_token))
            return
        remaining = int(state.get("resend_at", 0) - time.monotonic())
        if remaining > 0:
            self._send(code_page(self.server.page_token, mask_phone(state["phone"]),
                                 "flood", resend_after=remaining))
            return
        if state.get("sends", 0) >= MAX_CODE_SENDS:
            self._fail_terminal("attempts")
            return
        try:
            phone_code_hash = self.server.manager.start(state["phone"])
        except Exception as exc:
            self._send(code_page(self.server.page_token, mask_phone(state["phone"]),
                                 self._error_key(exc)))
            return
        with self.server.lock:
            self.server.state.update(phone_code_hash=phone_code_hash, code_attempts=0,
                                     sends=self.server.state.get("sends", 0) + 1,
                                     resend_at=time.monotonic() + RESEND_COOLDOWN)
        log("confirmation code re-requested")
        self._send(code_page(self.server.page_token, mask_phone(state["phone"]),
                             resend_after=RESEND_COOLDOWN))

    def _login_succeeded(self):
        log("sign-in succeeded; exporting session")
        succeeded = False
        try:
            try:
                session_string = self.server.manager.export_session()
            except Exception:
                self._send(failed_page("generic"))
                return
            auto_saved = try_set_session_secret(
                session_string, self.server.repo, self.server.secret_name,
                self.server.token_candidates)
            log("session stored as repository secret" if auto_saved
                else "automatic secret storage unavailable; session shown only in the browser")
            with self.server.lock:
                self.server.state["step"] = "done"
            self._send(done_page(auto_saved, None if auto_saved else session_string,
                                 self.server.secret_name))
            succeeded = True
        finally:
            # Even if the browser vanished mid-response, the one-shot server must shut down.
            self._finish_after_response(succeeded)

    def _verify(self, form):
        code = re.sub(r"\s", "", form.get("code", [""])[0] or "")
        with self.server.lock:
            state = dict(self.server.state)
        if state["step"] != "code" or not state.get("phone"):
            self._send(phone_page(self.server.page_token))
            return
        if not CODE_RE.match(code):
            self._send(code_page(self.server.page_token, mask_phone(state["phone"]), "code"))
            return
        try:
            self.server.manager.verify(state["phone"], code, state.get("phone_code_hash"))
        except Exception as exc:
            name = type(exc).__name__
            if name == "SessionPasswordNeededError":
                with self.server.lock:
                    self.server.state["step"] = "password"
                    self.server.state["password_attempts"] = 0
                log("two-step password required")
                self._send(password_page(self.server.page_token))
                return
            key = self._error_key(exc)
            if key == "expired":
                with self.server.lock:
                    self.server.state.update(step="phone", phone=None, phone_code_hash=None,
                                             resend_at=time.monotonic() + RESEND_COOLDOWN)
                self._send(phone_page(self.server.page_token, "expired"))
                return
            if key == "flood":
                # Server-imposed wait is not a wrong guess: it must not burn the attempt budget.
                self._send(code_page(self.server.page_token, mask_phone(state["phone"]), key))
                return
            with self.server.lock:
                self.server.state["code_attempts"] += 1
                attempts = self.server.state["code_attempts"]
            if attempts >= MAX_CODE_ATTEMPTS:
                self._fail_terminal("attempts")
                return
            self._send(code_page(self.server.page_token, mask_phone(state["phone"]), key))
            return
        self._login_succeeded()

    def _password(self, form):
        password = form.get("password", [""])[0] or ""
        with self.server.lock:
            state = dict(self.server.state)
        if state["step"] != "password":
            self._send(phone_page(self.server.page_token))
            return
        if not password:
            self._send(password_page(self.server.page_token, "password"))
            return
        try:
            self.server.manager.password(password)
        except Exception as exc:
            key = self._error_key(exc)
            if key == "flood":
                self._send(password_page(self.server.page_token, key))
                return
            with self.server.lock:
                self.server.state["password_attempts"] += 1
                attempts = self.server.state["password_attempts"]
            if attempts >= MAX_PASSWORD_ATTEMPTS:
                self._fail_terminal("attempts")
                return
            self._send(password_page(self.server.page_token, key))
            return
        self._login_succeeded()


# --------------------------------------------------------------- entry point

def main(argv=None):
    parser = argparse.ArgumentParser(description="One-shot Telegram login page (see module docstring)")
    parser.add_argument("--token-file", required=True,
                        help="file holding the one-time page token (deleted after reading)")
    parser.add_argument("--host", default="127.0.0.1")
    parser.add_argument("--port", type=int, default=8765)
    parser.add_argument("--timeout-seconds", type=int, default=900)
    parser.add_argument("--repo", default=os.environ.get("GITHUB_REPOSITORY", ""))
    parser.add_argument("--secret-name", default="TG_SESSION_STRING")
    args = parser.parse_args(argv)

    try:
        with open(args.token_file, encoding="utf-8") as fh:
            page_token = fh.read().strip()
    finally:
        try:
            os.unlink(args.token_file)
        except OSError:
            pass
    if len(page_token) < 32:
        print("[telegram-login] configuration error: page token is missing or too short",
              file=sys.stderr)
        return 2
    if not (os.environ.get("TG_API_ID") or "").strip().isdigit() \
            or not (os.environ.get("TG_API_HASH") or "").strip():
        print("[telegram-login] configuration error: TG_API_ID/TG_API_HASH secrets are not set",
              file=sys.stderr)
        return 2

    manager = TelethonLoginManager(make_client)
    candidates = [os.environ.get("GH_SECRETS_PAT"), os.environ.get("GIT_PAT"),
                  os.environ.get("GITHUB_TOKEN")]
    server = LoginServer((args.host, args.port), manager, page_token, args.repo,
                         args.secret_name, candidates)
    timer = threading.Timer(max(30, args.timeout_seconds), server.shutdown)
    timer.daemon = True
    timer.start()
    log("login page ready")
    try:
        server.serve_forever(poll_interval=0.25)
    finally:
        timer.cancel()
        manager.close()
        server.server_close()
    log("login page closed")
    return 0 if server.succeeded else 1


if __name__ == "__main__":
    sys.exit(main())
