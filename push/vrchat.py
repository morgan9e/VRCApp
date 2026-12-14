from __future__ import annotations

import asyncio
import base64
import json
import logging
import secrets
import time
from dataclasses import dataclass, field
from typing import Any, Awaitable, Callable
from urllib.parse import quote

import aiohttp

API = "https://api.vrchat.cloud/api/1/"
PIPELINE = "wss://pipeline.vrchat.cloud/"
USER_AGENT = "VRCApp-push/2.0 (personal notification relay)"

log = logging.getLogger("vrchat")


@dataclass
class Event:
    pref: str | None
    title: str
    body: str
    user_id: str | None = None
    thread: str = "general"

    def to_json(self) -> dict[str, Any]:
        return {"pref": self.pref, "title": self.title, "body": self.body, "userId": self.user_id, "thread": self.thread}

    @classmethod
    def from_json(cls, d: dict[str, Any]) -> Event:
        return cls(d.get("pref"), str(d.get("title", "")), str(d.get("body", "")),
                   d.get("userId") or None, str(d.get("thread") or "general"))


class SessionExpired(Exception):
    pass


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


@dataclass
class Friend:
    name: str = ""
    state: str | None = None
    location: str = "offline"
    status: str | None = None
    desc: str | None = None


class Watcher:
    def __init__(self, cookies: Callable[[], dict[str, str] | None], emit: Callable[[Event], Awaitable[None]],
                 on_expired: Callable[[], Awaitable[bool]]):
        self.cookies = cookies
        self.emit = emit
        self.on_expired = on_expired
        self.task: asyncio.Task | None = None
        self.http: aiohttp.ClientSession | None = None
        self.connected = False
        self.user: str | None = None
        self.last_event: float | None = None
        self.my_location = ""
        self.vip: set[str] = set()
        self.vip_loaded = 0.0
        self.friends: dict[str, Friend] = {}
        self.world_names: dict[str, str] = {}
        self.joining_sent: dict[str, str] = {}
        self.seen: set[str] = set()

    @property
    def running(self) -> bool:
        return bool(self.task and not self.task.done())

    def start(self) -> None:
        self.stop()
        self.task = asyncio.create_task(self._run())

    def stop(self) -> None:
        if self.task:
            self.task.cancel()
            self.task = None
        self.connected = False

    def status(self) -> dict[str, Any]:
        return {"user": self.user, "connected": self.connected, "favorites": len(self.vip), "lastEvent": self.last_event}

    async def _run(self) -> None:
        backoff = 5
        while True:
            cookies = self.cookies()
            if not cookies or not cookies.get("auth"):
                if not await self.on_expired():
                    return
                await asyncio.sleep(60)
                continue
            header = "; ".join(f"{k}={v}" for k, v in cookies.items() if v)
            self.http = aiohttp.ClientSession(headers={"User-Agent": USER_AGENT, "Cookie": header},
                                              cookie_jar=aiohttp.DummyCookieJar())
            try:
                await self._sync()
                token = (await self._get("auth"))["token"]
                received = await self._listen(token)
                if received:
                    backoff = 5
            except SessionExpired:
                log.warning("VRChat session expired")
                if not await self.on_expired():
                    return
                backoff = 60
            except (aiohttp.ClientError, asyncio.TimeoutError, KeyError, ValueError) as e:
                log.warning("connection problem: %r, retrying in %ss", e, backoff)
            except Exception:
                log.exception("unexpected error, retrying in %ss", backoff)
            finally:
                self.connected = False
                await self.http.close()
            await asyncio.sleep(backoff)
            backoff = min(backoff * 2, 300)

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
        me = await self._get("auth/user")
        self.user = me.get("displayName")
        presence = me.get("presence") or {}
        world, inst = presence.get("world", ""), presence.get("instance", "")
        if world.startswith("wrld_") and inst and inst not in ("offline", "private", "traveling"):
            self.my_location = inst if inst.startswith("wrld_") else f"{world}:{inst}"
        await self._load_vip()
        online = set(me.get("onlineFriends") or [])
        active = set(me.get("activeFriends") or [])
        for f in await self._paged("auth/user/friends", offline="false") + await self._paged("auth/user/friends", offline="true"):
            fid = f["id"]
            self.friends[fid] = Friend(
                name=f.get("displayName", fid),
                state="online" if fid in online else "active" if fid in active else "offline",
                location=f.get("location") or "offline",
                status=f.get("status"),
                desc=f.get("statusDescription"),
            )
        log.info("synced: %d friends, %d favorites", len(self.friends), len(self.vip))

    async def _load_vip(self) -> None:
        favs = await self._paged("favorites", type="friend")
        self.vip = {f["favoriteId"] for f in favs if f.get("favoriteId")}
        self.vip_loaded = time.time()

    async def _refresh_vip(self) -> None:
        self.vip_loaded = time.time()
        try:
            await self._load_vip()
        except Exception as e:
            log.warning("favorites refresh failed: %r", e)

    async def _listen(self, token: str) -> bool:
        assert self.http
        received = False
        async with self.http.ws_connect(PIPELINE, params={"auth": token}, heartbeat=30,
                                        timeout=aiohttp.ClientWSTimeout(ws_close=10)) as ws:
            self.connected = True
            log.info("pipeline connected")
            async for msg in ws:
                if msg.type != aiohttp.WSMsgType.TEXT:
                    break
                received = True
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
        return received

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

    def friend(self, uid: str, c: dict[str, Any] | None = None) -> Friend:
        f = self.friends.setdefault(uid, Friend(name=uid))
        user = (c or {}).get("user") or {}
        if user.get("displayName"):
            f.name = user["displayName"]
        return f

    async def push(self, pref: str | None, title: str, body: str, uid: str | None = None) -> None:
        await self.emit(Event(pref, title, body, uid, uid or "general"))

    async def handle(self, kind: str, c: dict[str, Any]) -> None:
        uid = c.get("userId", "")
        if kind == "friend-online":
            await self.friend_online(uid, c)
        elif kind == "friend-active":
            self.friend(uid, c).state = "active"
        elif kind == "friend-offline":
            await self.friend_offline(uid)
        elif kind == "friend-location":
            await self.friend_location(uid, c)
        elif kind == "friend-update":
            await self.friend_update(c.get("user") or {})
        elif kind == "friend-add":
            await self.push("friendAddRemove", self.friend(uid, c).name, "is now your friend", uid)
        elif kind == "friend-delete":
            await self.push("friendAddRemove", self.friend(uid).name, "is no longer your friend", uid)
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
        f = self.friend(uid, c)
        was = f.state if was == "?" else was
        f.state, f.location = "online", c.get("location") or "private"
        user = c.get("user") or {}
        f.status, f.desc = user.get("status", f.status), user.get("statusDescription", f.desc)
        if uid in self.vip and was != "online":
            where = await self.place(c.get("location"), (c.get("world") or {}).get("name"))
            await self.push("vipOnline", f.name, f"is online in {where}" if where else "is online", uid)

    async def friend_offline(self, uid: str) -> None:
        f = self.friend(uid)
        was = f.state
        f.state, f.location = "offline", "offline"
        self.joining_sent.pop(uid, None)
        if uid in self.vip and was in ("online", None):
            await self.push("vipOffline", f.name, "went offline", uid)

    async def friend_location(self, uid: str, c: dict[str, Any]) -> None:
        f = self.friend(uid, c)
        location = c.get("location") or ""
        traveling_to = c.get("travelingToLocation") or ""
        previous, was = f.location, f.state
        f.state, f.location = "online", location
        await self.friend_update(c.get("user") or {})
        if uid not in self.vip:
            return
        if was != "online":
            await self.friend_online(uid, c, was=was)
            return
        me = self.my_location
        target = traveling_to if location == "traveling" else location
        if parse_location(me)["kind"] == "instance" and target == me:
            if self.joining_sent.get(uid) != me:
                self.joining_sent[uid] = me
                await self.push("vipJoining", f.name, "is joining your instance", uid)
            return
        if target != me:
            self.joining_sent.pop(uid, None)
        if location != previous and parse_location(location)["kind"] == "instance":
            where = await self.place(location, (c.get("world") or {}).get("name"))
            await self.push("vipLocation", f.name, f"is now in {where}", uid)

    async def friend_update(self, user: dict[str, Any]) -> None:
        uid = user.get("id")
        if not uid:
            return
        known = uid in self.friends
        f = self.friend(uid, {"user": user})
        status, desc = user.get("status"), user.get("statusDescription")
        changed = known and ((status and f.status and status != f.status) or
                             (desc is not None and f.desc is not None and desc != f.desc))
        if status:
            f.status = status
        if desc is not None:
            f.desc = desc
        if changed and uid in self.vip:
            label = {"join me": "Join Me", "active": "Online", "ask me": "Ask Me", "busy": "Busy"}.get(status or "", status or "")
            await self.push("vipStatus", f.name, f"status: {label}" + (f" — {desc}" if desc else ""), uid)

    def first_time(self, nid: str | None) -> bool:
        if not nid:
            return True
        if nid in self.seen:
            return False
        self.seen.add(nid)
        return True

    async def notification(self, n: dict[str, Any]) -> None:
        if not self.first_time(n.get("id")):
            return
        kind = n.get("type")
        sender = n.get("senderUsername") or "Someone"
        uid = n.get("senderUserId")
        details = n.get("details") or {}
        if isinstance(details, str):
            try:
                details = json.loads(details)
            except ValueError:
                details = {}

        def quoted(key: str) -> str:
            msg = details.get(key) or ""
            return f" — “{msg}”" if msg else ""

        if kind == "invite":
            where = await self.place(details.get("worldId"), details.get("worldName"))
            await self.push("invite", sender, f"invited you to {where or 'their world'}{quoted('inviteMessage')}", uid)
        elif kind == "requestInvite":
            await self.push("requestInvite", sender, f"wants an invite{quoted('requestMessage')}", uid)
        elif kind == "inviteResponse":
            await self.push("inviteResponse", sender, f"responded to your invite{quoted('responseMessage')}", uid)
        elif kind == "requestInviteResponse":
            await self.push("inviteResponse", sender, f"responded to your invite request{quoted('responseMessage')}", uid)
        elif kind == "friendRequest":
            await self.push("friendRequest", sender, "sent you a friend request", uid)

    async def notification_v2(self, n: dict[str, Any]) -> None:
        if not self.first_time(n.get("id")):
            return
        kind = n.get("type") or ""
        title, message = n.get("title") or "", n.get("message") or ""
        if kind == "boop":
            emoji = (n.get("details") or {}).get("emojiId") or ""
            sender = n.get("senderUsername") or "Boop!"
            text = (title or message or "booped you").removeprefix(sender).strip() or "booped you"
            if emoji.startswith("default_"):
                text += f" ({emoji.removeprefix('default_')})"
            await self.push("boop", sender, text, n.get("senderUserId"))
        elif kind.startswith("group.") or kind == "instance.closed":
            fallback = {"group.announcement": "Group announcement", "group.invite": "Group invite",
                        "group.queueReady": "Instance queue ready", "instance.closed": "Instance closed",
                        "group.event.created": "New group event", "group.event.starting": "Group event starting",
                        "group.transfer": "Group transfer request"}.get(kind, "Group")
            await self.push("groups", title or fallback, message or kind)


class LoginError(Exception):
    def __init__(self, message: str, status: int = 400):
        super().__init__(message)
        self.status = status


TWO_FACTOR_PATHS = {"totp": "totp", "otp": "otp", "emailOtp": "emailotp"}


async def request(method: str, path: str, cookies: dict[str, str], **kw: Any) -> tuple[int, Any, dict[str, str]]:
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
        await request("PUT", "logout", cookies)
    except (aiohttp.ClientError, asyncio.TimeoutError) as e:
        log.warning("logout failed: %r", e)


def _error(body: Any, fallback: str) -> str:
    if isinstance(body, dict) and isinstance(body.get("error"), dict):
        return str(body["error"].get("message", fallback)).strip('"')
    return fallback


@dataclass
class Login:
    pending: dict[str, dict[str, Any]] = field(default_factory=dict)

    async def start(self, username: str, password: str, remembered_2fa: str | None) -> dict[str, Any]:
        enc = lambda s: quote(s, safe="-_.!~*'()")
        basic = base64.b64encode(f"{enc(username)}:{enc(password)}".encode()).decode()
        cookies = {"twoFactorAuth": remembered_2fa} if remembered_2fa else {}
        status, body, new = await request("GET", "auth/user", cookies, headers={"Authorization": f"Basic {basic}"})
        if status == 429:
            raise LoginError("Rate limited. Try later.", 429)
        if status != 200 or not isinstance(body, dict):
            raise LoginError(_error(body, f"Sign-in failed ({status})"), 401 if status == 401 else 502)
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
            raise LoginError("Sign-in expired.", 410)
        if method not in TWO_FACTOR_PATHS:
            raise LoginError("Unknown 2FA method.")
        status, body, new = await request("POST", f"auth/twofactorauth/{TWO_FACTOR_PATHS[method]}/verify",
                                          p["cookies"], json={"code": code})
        if status != 200 or not (isinstance(body, dict) and body.get("verified")):
            raise LoginError(_error(body, "Wrong code."), 401)
        p["cookies"].update(new)
        status, user, _ = await request("GET", "auth/user", p["cookies"])
        if status != 200 or not isinstance(user, dict) or not user.get("id"):
            raise LoginError(f"Sign-in failed ({status})", 502)
        del self.pending[pid]
        return {"cookies": p["cookies"], "user": user, "username": p["username"]}
