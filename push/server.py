#!/usr/bin/env python3
from __future__ import annotations

import argparse
import asyncio
import hashlib
import hmac
import json
import logging
import os
import secrets
import sqlite3
import time
from pathlib import Path
from typing import Any

import httpx
import jwt
from aiohttp import web

from vrchat import Event, Login, LoginError, Watcher, retire_session

HERE = Path(__file__).resolve().parent
MAX_TEXT = 1000
GONE = ("BadDeviceToken", "Unregistered", "DeviceTokenNotForTopic")
AGENT_TIMEOUT = 150
DEDUP_WINDOW = 120
HISTORY_KEEP = 1000

DEFAULT_PREFS: dict[str, bool] = {
    "vipOnline": True, "vipOffline": True, "vipJoining": True, "vipLocation": False, "vipStatus": False,
    "invite": True, "requestInvite": True, "inviteResponse": True, "boop": True,
    "friendRequest": True, "friendAddRemove": True, "groups": True, "sessionExpired": True,
}

log = logging.getLogger("push")


class Store:
    def __init__(self, path: Path, defaults: dict[str, Any]):
        self.path = path
        self.data: dict[str, Any] = dict(defaults)
        if path.exists():
            self.data.update(json.loads(path.read_text()))

    def save(self) -> None:
        tmp = self.path.with_suffix(".tmp")
        fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
        with os.fdopen(fd, "w") as f:
            json.dump(self.data, f, indent=2)
        os.replace(tmp, self.path)
        os.chmod(self.path, 0o600)


class History:
    def __init__(self, path: Path):
        os.close(os.open(path, os.O_RDWR | os.O_CREAT, 0o600))
        os.chmod(path, 0o600)
        self.db = sqlite3.connect(path, isolation_level=None)
        self.db.row_factory = sqlite3.Row
        self.db.execute("PRAGMA secure_delete = ON")
        self.db.execute("CREATE TABLE IF NOT EXISTS notifications (id INTEGER PRIMARY KEY AUTOINCREMENT,"
                        " time REAL NOT NULL, kind TEXT NOT NULL, title TEXT NOT NULL, body TEXT NOT NULL, userId TEXT)")

    def add(self, e: Event) -> None:
        try:
            self.db.execute("INSERT INTO notifications (time, kind, title, body, userId) VALUES (?, ?, ?, ?, ?)",
                            (time.time(), e.pref or "test", e.title, e.body[:MAX_TEXT], e.user_id))
            self.db.execute("DELETE FROM notifications WHERE id <= (SELECT id FROM notifications"
                            " ORDER BY id DESC LIMIT 1 OFFSET ?)", (HISTORY_KEEP,))
        except sqlite3.Error as err:
            log.warning("history not saved: %r", err)

    def page(self, before: int | None, limit: int) -> dict[str, Any]:
        rows = self.db.execute("SELECT * FROM notifications WHERE ? IS NULL OR id < ? ORDER BY id DESC LIMIT ?",
                               (before, before, limit + 1)).fetchall()
        return {"items": [dict(r) for r in rows[:limit]], "more": len(rows) > limit}

    def clear(self) -> None:
        self.db.execute("DELETE FROM notifications")


class APNs:
    def __init__(self, cfg: dict[str, Any]):
        self.key_id = cfg.get("apnsKeyId")
        self.team_id = cfg.get("teamId")
        self.topic = cfg.get("bundleId", "dev.m4n.vrcapp")
        key_path = cfg.get("apnsKeyPath")
        self.enabled = bool(key_path and self.key_id and self.team_id)
        self._key = Path(key_path).expanduser().read_text() if self.enabled else None
        self._token: tuple[str, float] | None = None
        self._http = httpx.AsyncClient(http2=True, timeout=15)

    def _jwt(self) -> str:
        if self._token and time.time() - self._token[1] < 50 * 60:
            return self._token[0]
        now = time.time()
        token = jwt.encode({"iss": self.team_id, "iat": int(now)}, self._key, algorithm="ES256",
                           headers={"kid": self.key_id})
        self._token = (token, now)
        return token

    async def send(self, device: str, sandbox: bool, e: Event) -> str | None:
        if not self.enabled:
            log.info("[dry run] %s: %s", e.title, e.body)
            return None
        payload: dict[str, Any] = {"aps": {"alert": {"title": e.title, "body": e.body[:MAX_TEXT]},
                                           "sound": "default", "thread-id": e.thread}}
        if e.user_id:
            payload["userId"] = e.user_id
        host = "api.sandbox.push.apple.com" if sandbox else "api.push.apple.com"
        try:
            r = await self._http.post(
                f"https://{host}/3/device/{device}", json=payload,
                headers={"authorization": f"bearer {self._jwt()}", "apns-topic": self.topic,
                         "apns-push-type": "alert", "apns-priority": "10"},
            )
        except httpx.HTTPError as err:
            log.warning("APNs request failed: %r", err)
            return "network"
        if r.status_code == 200:
            return None
        try:
            reason = r.json().get("reason", str(r.status_code))
        except ValueError:
            reason = str(r.status_code)
        log.warning("APNs %s: %s", r.status_code, reason)
        return reason


def key_hash(key: str) -> str:
    return hashlib.sha256(key.encode()).hexdigest()


def error(status: int, message: str) -> web.Response:
    return web.json_response({"error": message}, status=status)


def migrate(data: dict[str, Any]) -> dict[str, Any]:
    out = {k: data.get(k, {}) for k in ("devices", "agents", "prefs", "twoFactor")}
    if data.get("vrchat"):
        out["vrchat"] = data["vrchat"]
    users = data.get("users") or {}
    if len(users) == 1 and "vrchat" not in out:
        user = next(iter(users.values()))
        if user.get("cookies", {}).get("auth"):
            out["vrchat"] = {"cookies": user["cookies"], "name": user.get("name"),
                             "sessionValid": user.get("sessionValid", True)}
        out["prefs"] = out["prefs"] or user.get("prefs", {})
    out["devices"] = {h: d for h, d in out["devices"].items() if isinstance(d, dict) and d.get("token")}
    return out


class Server:
    def __init__(self, secret: str, state: Store, apns: APNs, history: History):
        self.secret, self.state, self.apns, self.history = secret, state, apns, history
        self.login = Login()
        self.recent: dict[tuple[str, str], float] = {}
        self.background: set[asyncio.Task] = set()
        self.watcher = Watcher(self._cookies, self.dispatch, self._expired)

    @property
    def data(self) -> dict[str, Any]:
        return self.state.data

    @property
    def prefs(self) -> dict[str, bool]:
        return {**DEFAULT_PREFS, **self.data["prefs"]}

    def _cookies(self) -> dict[str, str] | None:
        v = self.data.get("vrchat")
        return v["cookies"] if v and v.get("sessionValid", True) else None

    async def _expired(self) -> bool:
        if v := self.data.get("vrchat"):
            v["sessionValid"] = False
            self.state.save()
            await self.dispatch(Event("sessionExpired", "Session expired", "Sign the server in again."))
        return False

    def start(self) -> None:
        if self._cookies():
            self.watcher.start()

    def spawn(self, coro: Any) -> None:
        task = asyncio.create_task(coro)
        self.background.add(task)
        task.add_done_callback(self.background.discard)

    async def dispatch(self, e: Event, only: str | None = None) -> str | None:
        if e.pref and not self.prefs.get(e.pref, False):
            return None
        now = time.time()
        if only is None:
            self.recent = {k: t for k, t in self.recent.items() if now - t < DEDUP_WINDOW}
            if (e.title, e.body) in self.recent:
                return None
            self.recent[(e.title, e.body)] = now
        self.history.add(e)
        devices = self.data["devices"]
        last = None
        for h in [only] if only else list(devices):
            device = devices.get(h)
            if not device:
                continue
            last = await self.apns.send(device["token"], device["sandbox"], e)
            if last in GONE:
                log.warning("dropping device (%s)", last)
                del devices[h]
            elif last is None:
                device["lastPush"] = int(now)
        self.state.save()
        return last

    def status(self, device: dict[str, Any]) -> dict[str, Any]:
        v = self.data.get("vrchat")
        now = time.time()
        agents = [{"id": h[:12], "name": a.get("name"), "user": a.get("user"),
                   "online": now - a.get("lastSeen", 0) < AGENT_TIMEOUT and bool(a.get("connected")),
                   "lastSeen": a.get("lastSeen")}
                  for h, a in self.data["agents"].items()]
        return {
            "apns": "live" if self.apns.enabled else "dry-run",
            "lastPush": device.get("lastPush"),
            "prefs": self.prefs,
            "vrchat": {"user": v.get("name"), "sessionValid": v.get("sessionValid", True),
                       "connected": self.watcher.connected} if v else None,
            "agents": agents,
        }

    def password_ok(self, given: Any) -> bool:
        return hmac.compare_digest(str(given or "").encode(), self.secret.encode())

    async def finish_login(self, result: dict[str, Any]) -> None:
        user, cookies = result["user"], result["cookies"]
        if cookies.get("twoFactorAuth"):
            self.data["twoFactor"][result["username"].lower()] = cookies["twoFactorAuth"]
        old = (self.data.get("vrchat") or {}).get("cookies")
        self.data["vrchat"] = {"cookies": {k: v for k, v in cookies.items() if k in ("auth", "twoFactorAuth")},
                               "name": user.get("displayName"), "sessionValid": True}
        self.state.save()
        log.info("server signed in to VRChat")
        self.watcher.start()
        if old and old.get("auth") != cookies.get("auth"):
            self.spawn(retire_session(old))

    def make_app(self) -> web.Application:
        async def body_of(request: web.Request) -> dict[str, Any]:
            try:
                body = await request.json() if request.can_read_body else {}
            except ValueError:
                return {}
            return body if isinstance(body, dict) else {}

        def bearer(request: web.Request, table: str) -> tuple[str, dict[str, Any]] | None:
            key = request.headers.get("Authorization", "").removeprefix("Bearer ").strip()
            h = key_hash(key) if key else ""
            return (h, self.data[table][h]) if h in self.data[table] else None

        @web.middleware
        async def auth(request: web.Request, handler):
            request["body"] = await body_of(request)
            if request.path in ("/register", "/agent/register"):
                return await handler(request)
            table = "agents" if request.path.startswith("/agent/") else "devices"
            if not (found := bearer(request, table)):
                return error(401, "Not connected.")
            request["hash"], request["entry"] = found
            return await handler(request)

        def ok(request: web.Request) -> web.Response:
            return web.json_response(self.status(request["entry"]))

        async def register(request: web.Request) -> web.Response:
            b = request["body"]
            token = str(b.get("deviceToken", ""))
            if not token:
                return error(400, "deviceToken is required.")
            key = str(b.get("key") or "")
            if key_hash(key) not in self.data["devices"]:
                if not self.password_ok(b.get("serverPassword")):
                    return error(401, "Wrong server password.")
                if len(key) < 24:
                    key = secrets.token_urlsafe(24)
                log.info("new device")
            device = self.data["devices"].setdefault(key_hash(key), {"created": int(time.time())})
            device.update(token=token, sandbox=b.get("environment", "sandbox") == "sandbox")
            self.state.save()
            return web.json_response({"key": key, "status": self.status(device)})

        async def status(request: web.Request) -> web.Response:
            return ok(request)

        async def prefs(request: web.Request) -> web.Response:
            given = request["body"].get("prefs")
            if isinstance(given, dict):
                self.data["prefs"] = {k: bool(v) for k, v in given.items() if k in DEFAULT_PREFS}
                self.state.save()
            return ok(request)

        async def test(request: web.Request) -> web.Response:
            reason = await self.dispatch(Event(None, "VRCApp", "Test notification"), only=request["hash"])
            if reason:
                return error(410 if reason in GONE else 502, f"APNs: {reason}")
            return ok(request)

        async def history(request: web.Request) -> web.Response:
            try:
                before = int(request.query["before"]) if "before" in request.query else None
                limit = min(max(int(request.query.get("limit", 50)), 1), 200)
            except ValueError:
                return error(400, "before and limit must be numbers.")
            return web.json_response(self.history.page(before, limit))

        async def clear_history(request: web.Request) -> web.Response:
            self.history.clear()
            log.info("history cleared")
            return web.json_response({"ok": True})

        async def logout(request: web.Request) -> web.Response:
            del self.data["devices"][request["hash"]]
            self.state.save()
            log.info("device removed")
            return web.json_response({"ok": True})

        async def vrchat_login(request: web.Request) -> web.Response:
            b = request["body"]
            username, password = str(b.get("username", "")).strip(), str(b.get("password", ""))
            if not username or not password:
                return error(400, "Missing username or password.")
            try:
                result = await self.login.start(username, password, self.data["twoFactor"].get(username.lower()))
            except LoginError as e:
                return error(e.status, str(e))
            if "pending" in result:
                return web.json_response(result)
            await self.finish_login(result)
            return ok(request)

        async def vrchat_verify(request: web.Request) -> web.Response:
            b = request["body"]
            try:
                result = await self.login.verify(str(b.get("pending", "")), str(b.get("method", "")),
                                                 str(b.get("code", "")).strip())
            except LoginError as e:
                return error(e.status, str(e))
            await self.finish_login(result)
            return ok(request)

        async def vrchat_logout(request: web.Request) -> web.Response:
            self.watcher.stop()
            if v := self.data.pop("vrchat", None):
                self.state.save()
                log.info("server signed out of VRChat")
                self.spawn(retire_session(v["cookies"]))
            return ok(request)

        async def remove_agent(request: web.Request) -> web.Response:
            prefix = str(request["body"].get("id", ""))
            for h in [h for h in self.data["agents"] if prefix and h.startswith(prefix)]:
                del self.data["agents"][h]
                log.info("agent removed")
            self.state.save()
            return ok(request)

        async def agent_register(request: web.Request) -> web.Response:
            b = request["body"]
            if not self.password_ok(b.get("serverPassword")):
                return error(401, "Wrong server password.")
            key = secrets.token_urlsafe(24)
            self.data["agents"][key_hash(key)] = {"name": str(b.get("name") or "PC")[:40], "created": int(time.time())}
            self.state.save()
            log.info("new agent")
            return web.json_response({"key": key})

        async def agent_heartbeat(request: web.Request) -> web.Response:
            b, agent = request["body"], request["entry"]
            agent.update(lastSeen=int(time.time()), user=b.get("user"), connected=bool(b.get("connected")))
            self.state.save()
            return web.json_response({"ok": True})

        async def agent_event(request: web.Request) -> web.Response:
            e = Event.from_json(request["body"])
            if not e.title or not e.body:
                return error(400, "title and body are required.")
            request["entry"]["lastSeen"] = int(time.time())
            await self.dispatch(e)
            return web.json_response({"ok": True})

        app = web.Application(middlewares=[auth])
        app.add_routes([
            web.post("/register", register), web.get("/status", status), web.put("/prefs", prefs),
            web.post("/test", test), web.post("/logout", logout),
            web.get("/history", history), web.delete("/history", clear_history),
            web.post("/vrchat/login", vrchat_login), web.post("/vrchat/verify", vrchat_verify),
            web.post("/vrchat/logout", vrchat_logout), web.post("/agents/remove", remove_agent),
            web.post("/agent/register", agent_register), web.post("/agent/heartbeat", agent_heartbeat),
            web.post("/agent/event", agent_event),
        ])
        return app


def main() -> None:
    parser = argparse.ArgumentParser(description="VRCApp push server")
    parser.add_argument("--host", default=None)
    parser.add_argument("--port", type=int, default=None)
    parser.add_argument("-v", "--verbose", action="store_true")
    args = parser.parse_args()
    logging.basicConfig(level=logging.DEBUG if args.verbose else logging.INFO,
                        format="%(asctime)s %(levelname)s %(message)s", datefmt="%H:%M:%S")
    for noisy in ("aiohttp.access", "httpx", "httpcore", "hpack"):
        logging.getLogger(noisy).setLevel(logging.WARNING)

    cfg = Store(HERE / "config.json", {"host": "127.0.0.1", "port": 8787, "bundleId": "dev.m4n.vrcapp"})
    if not cfg.data.get("secret"):
        cfg.data["secret"] = secrets.token_urlsafe(24)
        print(f"New password in {cfg.path}")
    cfg.save()
    state = Store(HERE / "state.json", {})
    state.data = migrate(state.data)
    state.save()

    async def run() -> None:
        apns = APNs(cfg.data)
        log.info("APNs: %s", f"key {apns.key_id}" if apns.enabled else "no key, dry run")
        server = Server(cfg.data["secret"], state, apns, History(HERE / "history.db"))
        server.start()
        runner = web.AppRunner(server.make_app(), access_log=None)
        await runner.setup()
        host, port = args.host or cfg.data["host"], args.port or cfg.data["port"]
        await web.TCPSite(runner, host, port).start()
        log.info("listening on http://%s:%s (%d devices, %d agents)", host, port,
                 len(state.data["devices"]), len(state.data["agents"]))
        await asyncio.Event().wait()

    try:
        asyncio.run(run())
    except KeyboardInterrupt:
        pass


if __name__ == "__main__":
    main()
