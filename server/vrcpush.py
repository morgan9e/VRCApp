#!/usr/bin/env python3

from __future__ import annotations

import argparse
import asyncio
import base64
import hashlib
import hmac
import json
import logging
import os
import secrets
import time
from pathlib import Path
from typing import Any
from urllib.parse import quote

import aiohttp
import httpx
import jwt
from aiohttp import web

API = "https://api.vrchat.cloud/api/1/"
PIPELINE = "wss://pipeline.vrchat.cloud/"
USER_AGENT = "VRCApp-push/1.0 (personal notification relay)"
HERE = Path(__file__).resolve().parent

log = logging.getLogger("vrcpush")

DEFAULT_PREFS: dict[str, bool] = {
    "vipOnline": True,
    "vipOffline": True,
    "vipJoining": True,
    "vipLocation": False,
    "vipStatus": False,
    "invite": True,
    "requestInvite": True,
    "inviteResponse": True,
    "boop": True,
    "friendRequest": True,
    "friendAddRemove": True,
    "groups": True,
    "sessionExpired": True,
}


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


def parse_location(loc: str | None) -> dict[str, Any]:
    loc = loc or ""
    if loc in ("", "offline", "offline:offline"):
        return {"kind": "offline"}
    if loc in ("private", "private:private"):
        return {"kind": "private"}
    if loc in ("traveling", "traveling:traveling"):
        return {"kind": "traveling"}
    world, _, rest = loc.partition(":")
    if not world.startswith("wrld_"):
        return {"kind": "offline"}
    parts = rest.split("~")
    info: dict[str, Any] = {"kind": "instance", "worldId": world, "name": parts[0], "access": "Public"}
    tags = {}
    for p in parts[1:]:
        key, _, val = p.partition("(")
        tags[key] = val.rstrip(")") if val else ""
    if "hidden" in tags:
        info["access"] = "Friends+"
    elif "friends" in tags:
        info["access"] = "Friends"
    elif "private" in tags:
        info["access"] = "Invite+" if "canRequestInvite" in tags else "Invite"
    elif "group" in tags:
        info["access"] = {"public": "Group Public", "plus": "Group+", "members": "Group"}.get(
            tags.get("groupAccessType", ""), "Group"
        )
    return info


class APNs:
    def __init__(self, cfg: dict[str, Any]):
        self.key_path = cfg.get("apnsKeyPath")
        self.key_id = cfg.get("apnsKeyId")
        self.team_id = cfg.get("teamId")
        self.topic = cfg.get("bundleId", "dev.m4n.vrcapp")
        self.enabled = bool(self.key_path and self.key_id and self.team_id)
        self._key = Path(self.key_path).expanduser().read_text() if self.enabled else None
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

    async def send(self, device: str, sandbox: bool, title: str, body: str,
                   thread: str = "general", extra: dict[str, Any] | None = None) -> str | None:
        if not self.enabled:
            log.info("[dry run] %s: %s", title, body)
            return None
        host = "api.sandbox.push.apple.com" if sandbox else "api.push.apple.com"
        payload = {"aps": {"alert": {"title": title, "body": body}, "sound": "default",
                           "thread-id": thread}, **(extra or {})}
        try:
            r = await self._http.post(
                f"https://{host}/3/device/{device}",
                json=payload,
                headers={"authorization": f"bearer {self._jwt()}", "apns-topic": self.topic,
                         "apns-push-type": "alert", "apns-priority": "10"},
            )
        except httpx.HTTPError as e:
            log.warning("APNs request failed: %s", e)
            return "network"
        if r.status_code == 200:
            log.info("pushed: %s: %s", title, body)
            return None
        reason = r.json().get("reason", str(r.status_code)) if r.content else str(r.status_code)
        log.warning("APNs %s: %s", r.status_code, reason)
        return reason


class SessionExpired(Exception):
    pass


class Watcher:

    def __init__(self, uid: str, state: Store, apns: APNs):
        self.uid = uid
        self.state = state
        self.apns = apns
        self.task: asyncio.Task | None = None
        self.http: aiohttp.ClientSession | None = None
        self.connected = False
        self.last_event: float | None = None
        self.me: dict[str, Any] = {}
        self.my_location = ""
        self.vip: set[str] = set()
        self.vip_loaded = 0.0
        self.friends: dict[str, dict[str, Any]] = {}
        self.world_names: dict[str, str] = {}
        self.joining_sent: dict[str, str] = {}
        self.seen_notifications: set[str] = set()


    def restart(self) -> None:
        self.stop()
        if self.user.get("cookies", {}).get("auth") and self.user.get("sessionValid", True):
            self.task = asyncio.create_task(self._run())

    def stop(self) -> None:
        if self.task:
            self.task.cancel()
            self.task = None
        self.connected = False

    @property
    def user(self) -> dict[str, Any]:
        return self.state.data.setdefault("users", {}).setdefault(self.uid, {})

    async def _run(self) -> None:
        cookies = self.user["cookies"]
        cookie_header = "; ".join(f"{k}={v}" for k, v in cookies.items() if v)
        self.http = aiohttp.ClientSession(headers={"User-Agent": USER_AGENT, "Cookie": cookie_header})
        backoff = 5
        try:
            while True:
                try:
                    await self._sync()
                    token = (await self._get("auth"))["token"]
                    await self._listen(token)
                    backoff = 5
                except SessionExpired:
                    log.warning("[%s] VRChat session expired", self.uid)
                    self.user["sessionValid"] = False
                    self.state.save()
                    await self.push("sessionExpired", "VRCApp", "Lost your VRChat session. Open the app to reconnect.")
                    return
                except (aiohttp.ClientError, asyncio.TimeoutError, KeyError, ValueError) as e:
                    log.warning("[%s] connection problem: %r, retrying in %ss", self.uid, e, backoff)
                except Exception:
                    log.exception("[%s] unexpected error, retrying in %ss", self.uid, backoff)
                self.connected = False
                await asyncio.sleep(backoff)
                backoff = min(backoff * 2, 300)
        finally:
            self.connected = False
            await self.http.close()


    async def _get(self, path: str, **params: Any) -> Any:
        assert self.http
        async with self.http.get(API + path, params=params, timeout=aiohttp.ClientTimeout(total=30)) as r:
            if r.status == 401:
                raise SessionExpired()
            if r.status == 429:
                raise aiohttp.ClientError("rate limited")
            r.raise_for_status()
            return await r.json()

    async def _paged(self, path: str, **params: Any) -> list[dict[str, Any]]:
        out: list[dict[str, Any]] = []
        offset = 0
        while True:
            page = await self._get(path, n=100, offset=offset, **params)
            out += page
            if len(page) < 100 or offset > 2000:
                return out
            offset += 100

    async def _sync(self) -> None:
        self.me = await self._get("auth/user")
        self.user["sessionValid"] = True
        self.user["name"] = self.me.get("displayName")
        self.state.save()
        presence = self.me.get("presence") or {}
        world, inst = presence.get("world", ""), presence.get("instance", "")
        if world.startswith("wrld_") and inst and inst not in ("offline", "private", "traveling"):
            self.my_location = inst if inst.startswith("wrld_") else f"{world}:{inst}"
        await self._load_vip()
        online = set(self.me.get("onlineFriends") or [])
        active = set(self.me.get("activeFriends") or [])
        for f in await self._paged("auth/user/friends", offline="false") + await self._paged("auth/user/friends", offline="true"):
            fid = f["id"]
            self.friends[fid] = {
                "name": f.get("displayName", fid),
                "state": "online" if fid in online else "active" if fid in active else "offline",
                "location": f.get("location") or "offline",
                "status": f.get("status"),
                "desc": f.get("statusDescription"),
            }
        log.info("synced %s: %d friends, %d favorites", self.me.get("displayName"), len(self.friends), len(self.vip))

    async def _load_vip(self) -> None:
        favs = await self._paged("favorites", type="friend")
        self.vip = {f["favoriteId"] for f in favs if f.get("favoriteId")}
        self.vip_loaded = time.time()

    async def world_name(self, world_id: str | None) -> str | None:
        if not world_id or not world_id.startswith("wrld_"):
            return None
        if world_id not in self.world_names:
            try:
                self.world_names[world_id] = (await self._get(f"worlds/{world_id}")).get("name", "a world")
            except (aiohttp.ClientError, asyncio.TimeoutError):
                return None
        return self.world_names[world_id]

    async def place(self, location: str | None, world_name: str | None = None) -> str:
        info = parse_location(location)
        if info["kind"] == "private":
            return "a private world"
        if info["kind"] != "instance":
            return ""
        name = world_name or await self.world_name(info["worldId"]) or "a world"
        return f"{name} ({info['access']})"


    async def _listen(self, token: str) -> None:
        assert self.http
        log.info("[%s] connecting to pipeline", self.user.get("name"))
        async with self.http.ws_connect(PIPELINE, params={"auth": token}, heartbeat=30,
                                        timeout=aiohttp.ClientWSTimeout(ws_close=10)) as ws:
            self.connected = True
            log.info("[%s] pipeline connected", self.user.get("name"))
            async for msg in ws:
                if msg.type != aiohttp.WSMsgType.TEXT:
                    break
                self.last_event = time.time()
                try:
                    outer = json.loads(msg.data)
                    content = outer.get("content")
                    if isinstance(content, str) and content[:1] in "{[":
                        content = json.loads(content)
                    await self.handle(outer.get("type", ""), content if isinstance(content, dict) else {})
                except SessionExpired:
                    raise
                except Exception:
                    log.exception("failed to handle event")
                if time.time() - self.vip_loaded > 600:
                    asyncio.create_task(self._refresh_vip())
        log.info("pipeline closed")

    async def _refresh_vip(self) -> None:
        self.vip_loaded = time.time()
        try:
            await self._load_vip()
        except Exception as e:
            log.warning("favorites refresh failed: %r", e)


    def name_of(self, uid: str, content: dict[str, Any] | None = None) -> str:
        user = (content or {}).get("user") or {}
        if user.get("displayName"):
            self.friends.setdefault(uid, {})["name"] = user["displayName"]
        return self.friends.get(uid, {}).get("name") or uid

    async def handle(self, kind: str, c: dict[str, Any]) -> None:
        log.debug("event %s", kind)
        uid = c.get("userId", "")
        if kind == "friend-online":
            await self.friend_online(uid, c)
        elif kind == "friend-active":
            self.name_of(uid, c)
            self.friends.setdefault(uid, {})["state"] = "active"
        elif kind == "friend-offline":
            await self.friend_offline(uid)
        elif kind == "friend-location":
            await self.friend_location(uid, c)
        elif kind == "friend-update":
            await self.friend_update(c.get("user") or {})
        elif kind == "friend-add":
            name = self.name_of(uid, c)
            await self.push("friendAddRemove", name, "is now your friend", thread=uid, extra={"userId": uid})
        elif kind == "friend-delete":
            await self.push("friendAddRemove", self.name_of(uid), "is no longer your friend", thread=uid)
            self.vip.discard(uid)
        elif kind == "user-location":
            self.my_location = c.get("location") or ""
            if parse_location(self.my_location)["kind"] != "instance":
                self.my_location = c.get("travelingToLocation") or self.my_location
        elif kind == "notification":
            await self.notification(c)
        elif kind == "notification-v2":
            await self.notification_v2(c)

    async def friend_online(self, uid: str, c: dict[str, Any], was: str | None = "?") -> None:
        name = self.name_of(uid, c)
        f = self.friends.setdefault(uid, {"name": name})
        was = f.get("state") if was == "?" else was
        f.update(state="online", location=c.get("location") or "private")
        user = c.get("user") or {}
        f["status"], f["desc"] = user.get("status", f.get("status")), user.get("statusDescription", f.get("desc"))
        if uid in self.vip and was != "online":
            where = await self.place(c.get("location"), (c.get("world") or {}).get("name"))
            await self.push("vipOnline", name, f"is online in {where}" if where else "is online",
                            thread=uid, extra={"userId": uid})

    async def friend_offline(self, uid: str) -> None:
        f = self.friends.setdefault(uid, {})
        was = f.get("state")
        f.update(state="offline", location="offline")
        self.joining_sent.pop(uid, None)
        if uid in self.vip and was in ("online", None):
            await self.push("vipOffline", self.name_of(uid), "went offline", thread=uid, extra={"userId": uid})

    async def friend_location(self, uid: str, c: dict[str, Any]) -> None:
        name = self.name_of(uid, c)
        f = self.friends.setdefault(uid, {"name": name})
        location = c.get("location") or ""
        traveling_to = c.get("travelingToLocation") or ""
        previous = f.get("location")
        was = f.get("state")
        f.update(state="online", location=location)
        await self.friend_update(c.get("user") or {})
        if uid not in self.vip:
            return
        if was != "online":
            await self.friend_online(uid, c, was=was)
            return

        me = self.my_location
        mine = parse_location(me)["kind"] == "instance"
        target = traveling_to if location == "traveling" else location
        if mine and target == me:
            if self.joining_sent.get(uid) != me:
                self.joining_sent[uid] = me
                await self.push("vipJoining", name, "is joining your instance", thread=uid, extra={"userId": uid})
            return
        if target != me:
            self.joining_sent.pop(uid, None)
        if location != previous and parse_location(location)["kind"] == "instance":
            where = await self.place(location, (c.get("world") or {}).get("name"))
            await self.push("vipLocation", name, f"is now in {where}", thread=uid, extra={"userId": uid})

    async def friend_update(self, user: dict[str, Any]) -> None:
        uid = user.get("id")
        if not uid:
            return
        f = self.friends.setdefault(uid, {})
        if user.get("displayName"):
            f["name"] = user["displayName"]
        status, desc = user.get("status"), user.get("statusDescription")
        changed = ("status" in f and status and status != f.get("status")) or \
                  ("desc" in f and desc is not None and desc != f.get("desc"))
        if status:
            f["status"] = status
        if desc is not None:
            f["desc"] = desc
        if changed and uid in self.vip:
            label = {"join me": "Join Me", "active": "Online", "ask me": "Ask Me", "busy": "Busy"}.get(status or "", status or "")
            text = f"status: {label}" + (f" — {desc}" if desc else "")
            await self.push("vipStatus", f.get("name") or uid, text, thread=uid, extra={"userId": uid})

    async def notification(self, n: dict[str, Any]) -> None:
        nid = n.get("id")
        if nid in self.seen_notifications:
            return
        if nid:
            self.seen_notifications.add(nid)
        kind = n.get("type")
        sender = n.get("senderUsername") or "Someone"
        details = n.get("details") or {}
        if isinstance(details, str):
            try:
                details = json.loads(details)
            except ValueError:
                details = {}

        def suffix(key: str) -> str:
            msg = details.get(key) or ""
            return f" — “{msg}”" if msg else ""

        extra = {"userId": n.get("senderUserId")} if n.get("senderUserId") else {}
        if kind == "invite":
            where = await self.place(details.get("worldId"), details.get("worldName"))
            await self.push("invite", sender, f"invited you to {where or 'their world'}{suffix('inviteMessage')}", extra=extra)
        elif kind == "requestInvite":
            await self.push("requestInvite", sender, f"is requesting an invite{suffix('requestMessage')}", extra=extra)
        elif kind == "inviteResponse":
            await self.push("inviteResponse", sender, f"responded to your invite{suffix('responseMessage')}", extra=extra)
        elif kind == "requestInviteResponse":
            await self.push("inviteResponse", sender, f"responded to your invite request{suffix('responseMessage')}", extra=extra)
        elif kind == "friendRequest":
            await self.push("friendRequest", sender, "sent you a friend request", extra=extra)

    async def notification_v2(self, n: dict[str, Any]) -> None:
        nid = n.get("id")
        if nid in self.seen_notifications:
            return
        if nid:
            self.seen_notifications.add(nid)
        kind = n.get("type") or ""
        title, message = n.get("title") or "", n.get("message") or ""
        if kind == "boop":
            emoji = ((n.get("details") or {}).get("emojiId") or "")
            sender = n.get("senderUsername") or "Boop!"
            text = (title or message or "booped you").removeprefix(sender).strip() or "booped you"
            if emoji.startswith("default_"):
                text += f" ({emoji.removeprefix('default_')})"
            await self.push("boop", sender, text,
                            extra={"userId": n.get("senderUserId")} if n.get("senderUserId") else None)
        elif kind.startswith("group.") or kind == "instance.closed":
            fallback = {"group.announcement": "Group announcement", "group.invite": "Group invite",
                        "group.queueReady": "Instance queue ready", "instance.closed": "Instance closed",
                        "group.event.created": "New group event", "group.event.starting": "Group event starting",
                        "group.transfer": "Group transfer request"}.get(kind, "Group")
            await self.push("groups", title or fallback, message or kind)


    async def push(self, pref: str | None, title: str, body: str, thread: str = "general",
                   extra: dict[str, Any] | None = None) -> None:
        prefs = {**DEFAULT_PREFS, **self.user.get("prefs", {})}
        if pref and not prefs.get(pref, False):
            log.debug("muted (%s): %s %s", pref, title, body)
            return
        devices = self.user.setdefault("devices", {})
        if not devices and self.apns.enabled:
            return
        for token, info in list(devices.items()) or [("-", {})]:
            reason = await self.apns.send(token, info.get("sandbox", True), title, body, thread, extra)
            if reason in ("BadDeviceToken", "Unregistered", "DeviceTokenNotForTopic"):
                log.warning("dropping device token (%s)", reason)
                devices.pop(token, None)
                self.state.save()


class LoginError(Exception):
    def __init__(self, message: str, status: int = 400):
        super().__init__(message)
        self.status = status


TWO_FACTOR_PATHS = {"totp": "totp", "otp": "otp", "emailOtp": "emailotp"}


def _encode(s: str) -> str:
    return quote(s, safe="-_.!~*'()")


async def _vrc_request(method: str, path: str, cookies: dict[str, str], **kw: Any) -> tuple[int, Any, dict[str, str]]:
    headers = {"User-Agent": USER_AGENT, **kw.pop("headers", {})}
    if cookies:
        headers["Cookie"] = "; ".join(f"{k}={v}" for k, v in cookies.items() if v)
    async with aiohttp.ClientSession(cookie_jar=aiohttp.DummyCookieJar()) as http:
        async with http.request(method, API + path, headers=headers,
                                timeout=aiohttp.ClientTimeout(total=30), **kw) as r:
            new = {k: m.value for k, m in r.cookies.items() if k in ("auth", "twoFactorAuth")}
            try:
                body = await r.json(content_type=None)
            except ValueError:
                body = None
            return r.status, body, new


async def retire_session(cookies: dict[str, str]) -> None:
    try:
        await _vrc_request("PUT", "logout", cookies)
    except (aiohttp.ClientError, asyncio.TimeoutError) as e:
        log.warning("couldn't end old VRChat session: %r", e)


def _error_message(body: Any, fallback: str) -> str:
    if isinstance(body, dict) and isinstance(body.get("error"), dict):
        return str(body["error"].get("message", fallback)).strip('"')
    return fallback


class Login:

    def __init__(self) -> None:
        self.pending: dict[str, dict[str, Any]] = {}

    async def start(self, username: str, password: str, remembered_2fa: str | None) -> dict[str, Any]:
        basic = base64.b64encode(f"{_encode(username)}:{_encode(password)}".encode()).decode()
        cookies = {"twoFactorAuth": remembered_2fa} if remembered_2fa else {}
        status, body, new = await _vrc_request("GET", "auth/user", cookies, headers={"Authorization": f"Basic {basic}"})
        if status == 429:
            raise LoginError("VRChat is rate limiting sign-ins. Try again later.", 429)
        if status != 200 or not isinstance(body, dict):
            raise LoginError(_error_message(body, f"VRChat sign-in failed ({status})"), 401 if status == 401 else 502)
        cookies.update(new)
        if body.get("requiresTwoFactorAuth"):
            pid = secrets.token_urlsafe(16)
            self.pending[pid] = {"cookies": cookies, "username": username, "created": time.time()}
            return {"pending": pid, "twoFactor": body["requiresTwoFactorAuth"]}
        return {"cookies": cookies, "user": body, "username": username}

    async def verify(self, pid: str, method: str, code: str) -> dict[str, Any]:
        self.pending = {k: v for k, v in self.pending.items() if time.time() - v["created"] < 600}
        p = self.pending.get(pid)
        if not p:
            raise LoginError("Sign-in expired. Start again.", 410)
        if method not in TWO_FACTOR_PATHS:
            raise LoginError("Unknown 2FA method.")
        status, body, new = await _vrc_request("POST", f"auth/twofactorauth/{TWO_FACTOR_PATHS[method]}/verify",
                                               p["cookies"], json={"code": code})
        if status != 200 or not (isinstance(body, dict) and body.get("verified")):
            raise LoginError(_error_message(body, "That code didn't work."), 401)
        p["cookies"].update(new)
        status, user, _ = await _vrc_request("GET", "auth/user", p["cookies"])
        if status != 200 or not isinstance(user, dict) or not user.get("id"):
            raise LoginError(f"VRChat sign-in failed after 2FA ({status})", 502)
        del self.pending[pid]
        return {"cookies": p["cookies"], "user": user, "username": p["username"]}


def key_hash(key: str) -> str:
    return hashlib.sha256(key.encode()).hexdigest()


class Server:
    def __init__(self, cfg: Store, state: Store, apns: APNs):
        self.cfg, self.state, self.apns = cfg, state, apns
        self.login = Login()
        self.watchers: dict[str, Watcher] = {}
        self.background: set[asyncio.Task] = set()
        state.data.setdefault("users", {})
        state.data.setdefault("keys", {})
        state.data.setdefault("twoFactor", {})

    def watcher(self, uid: str) -> Watcher:
        if uid not in self.watchers:
            self.watchers[uid] = Watcher(uid, self.state, self.apns)
        return self.watchers[uid]

    def start_all(self) -> None:
        for uid in self.state.data["users"]:
            self.watcher(uid).restart()

    def status(self, uid: str) -> dict[str, Any]:
        w = self.watcher(uid)
        user = w.user
        return {
            "connected": w.connected,
            "sessionValid": user.get("sessionValid"),
            "user": user.get("name"),
            "favorites": len(w.vip),
            "devices": len(user.get("devices", {})),
            "apns": "live" if self.apns.enabled else "dry-run",
            "lastEvent": w.last_event,
            "prefs": {**DEFAULT_PREFS, **user.get("prefs", {})},
        }

    async def finish_login(self, result: dict[str, Any], previous_key: str | None) -> dict[str, Any]:
        user, cookies = result["user"], result["cookies"]
        uid = user["id"]
        if cookies.get("twoFactorAuth"):
            self.state.data["twoFactor"][result["username"].lower()] = cookies["twoFactorAuth"]
        record = self.state.data["users"].setdefault(uid, {})
        old = record.get("cookies")
        record.update(cookies={k: v for k, v in cookies.items() if k in ("auth", "twoFactorAuth")},
                      sessionValid=True, name=user.get("displayName"))
        record.setdefault("prefs", {})
        record.setdefault("devices", {})
        keys = self.state.data["keys"]
        if previous_key:
            keys.pop(key_hash(previous_key), None)
        key = secrets.token_urlsafe(32)
        keys[key_hash(key)] = {"userId": uid, "created": int(time.time())}
        self.state.save()
        log.info("signed in %s (%s)", user.get("displayName"), uid)
        self.watcher(uid).restart()
        if old and old.get("auth") != record["cookies"].get("auth"):
            task = asyncio.create_task(retire_session(old))
            self.background.add(task)
            task.add_done_callback(self.background.discard)
        return {"deviceKey": key, "status": self.status(uid)}

    def make_app(self) -> web.Application:
        secret = self.cfg.data["secret"]

        async def body_of(request: web.Request) -> dict[str, Any]:
            try:
                body = await request.json() if request.can_read_body else {}
            except ValueError:
                raise web.HTTPBadRequest(text="invalid JSON")
            return body if isinstance(body, dict) else {}

        @web.middleware
        async def auth(request: web.Request, handler):
            if request.path in ("/login", "/verify"):
                body = await body_of(request)
                given = str(body.get("serverPassword", ""))
                if not hmac.compare_digest(given.encode(), secret.encode()):
                    return web.json_response({"error": "Wrong server password."}, status=401)
                request["body"] = body
                return await handler(request)
            key = request.headers.get("Authorization", "").removeprefix("Bearer ").strip()
            entry = self.state.data["keys"].get(key_hash(key)) if key else None
            if not entry or entry["userId"] not in self.state.data["users"]:
                return web.json_response({"error": "Not signed in."}, status=401)
            request["uid"], request["key"] = entry["userId"], key
            request["body"] = await body_of(request)
            return await handler(request)

        def fail(e: LoginError) -> web.Response:
            return web.json_response({"error": str(e)}, status=e.status)

        async def login(request: web.Request) -> web.Response:
            b = request["body"]
            username, password = str(b.get("username", "")).strip(), str(b.get("password", ""))
            if not username or not password:
                return web.json_response({"error": "Username and password are required."}, status=400)
            try:
                result = await self.login.start(username, password, self.state.data["twoFactor"].get(username.lower()))
            except LoginError as e:
                return fail(e)
            if "pending" in result:
                return web.json_response(result)
            return web.json_response(await self.finish_login(result, b.get("previousKey")))

        async def verify(request: web.Request) -> web.Response:
            b = request["body"]
            try:
                result = await self.login.verify(str(b.get("pending", "")), str(b.get("method", "")),
                                                 str(b.get("code", "")).strip())
            except LoginError as e:
                return fail(e)
            return web.json_response(await self.finish_login(result, b.get("previousKey")))

        async def register(request: web.Request) -> web.Response:
            b, uid = request["body"], request["uid"]
            user = self.state.data["users"][uid]
            entry = self.state.data["keys"][key_hash(request["key"])]
            if token := b.get("deviceToken"):
                if entry.get("deviceToken") not in (None, token):
                    user["devices"].pop(entry["deviceToken"], None)
                entry["deviceToken"] = token
                user["devices"][token] = {"sandbox": b.get("environment", "sandbox") == "sandbox",
                                          "updated": int(time.time())}
            if isinstance(b.get("prefs"), dict):
                user["prefs"] = {k: bool(v) for k, v in b["prefs"].items() if k in DEFAULT_PREFS}
            self.state.save()
            w = self.watcher(uid)
            if user.get("sessionValid", True) and (w.task is None or w.task.done()):
                w.restart()
            return web.json_response(self.status(uid))

        async def logout(request: web.Request) -> web.Response:
            uid = request["uid"]
            entry = self.state.data["keys"].pop(key_hash(request["key"]), {})
            user = self.state.data["users"][uid]
            if token := entry.get("deviceToken"):
                user["devices"].pop(token, None)
            gone = None
            if not any(k["userId"] == uid for k in self.state.data["keys"].values()):
                self.watcher(uid).stop()
                self.watchers.pop(uid, None)
                gone = self.state.data["users"].pop(uid)
                log.info("signed out %s (%s)", gone.get("name"), uid)
            self.state.save()
            if gone and gone.get("cookies"):
                await retire_session(gone["cookies"])
            return web.json_response({"ok": True})

        async def get_status(request: web.Request) -> web.Response:
            return web.json_response(self.status(request["uid"]))

        async def test(request: web.Request) -> web.Response:
            await self.watcher(request["uid"]).push(None, "VRCApp", "Test notification")
            return web.json_response(self.status(request["uid"]))

        app = web.Application(middlewares=[auth])
        app.add_routes([web.post("/login", login), web.post("/verify", verify),
                        web.post("/register", register), web.post("/logout", logout),
                        web.get("/status", get_status), web.post("/test", test)])
        return app


def main() -> None:
    parser = argparse.ArgumentParser(description="VRCApp push server")
    parser.add_argument("--host", default=None, help="listen address (default from config, 0.0.0.0)")
    parser.add_argument("--port", type=int, default=None)
    parser.add_argument("-v", "--verbose", action="store_true")
    args = parser.parse_args()
    logging.basicConfig(level=logging.DEBUG if args.verbose else logging.INFO,
                        format="%(asctime)s %(levelname)s %(message)s", datefmt="%H:%M:%S")
    for noisy in ("aiohttp.access", "httpx", "httpcore", "hpack"):
        logging.getLogger(noisy).setLevel(logging.WARNING)

    cfg = Store(HERE / "config.json", {"host": "0.0.0.0", "port": 8787, "bundleId": "dev.m4n.vrcapp"})
    if not cfg.data.get("secret"):
        cfg.data["secret"] = secrets.token_urlsafe(24)
        print(f"Server password written to {cfg.path}")
    cfg.save()
    state = Store(HERE / "state.json", {})
    if "cookies" in state.data:
        state.data = {}
        state.save()

    async def run() -> None:
        apns = APNs(cfg.data)
        log.info("APNs: %s", f"key {apns.key_id}" if apns.enabled else "no key, dry run")
        server = Server(cfg, state, apns)
        server.start_all()
        runner = web.AppRunner(server.make_app(), access_log=None)
        await runner.setup()
        host, port = args.host or cfg.data["host"], args.port or cfg.data["port"]
        await web.TCPSite(runner, host, port).start()
        log.info("listening on http://%s:%s (%d users)", host, port, len(state.data["users"]))
        await asyncio.Event().wait()

    try:
        asyncio.run(run())
    except KeyboardInterrupt:
        pass


if __name__ == "__main__":
    main()
