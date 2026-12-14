#!/usr/bin/env python3
from __future__ import annotations

import argparse
import asyncio
import base64
import getpass
import json
import logging
import os
import socket
import sqlite3
import sys
from pathlib import Path
from typing import Any

import aiohttp

from vrchat import Event, Watcher

HERE = Path(__file__).resolve().parent
CONFIG = HERE / "agent.json"
VRCX_DB = Path(os.environ.get("APPDATA") or Path.home() / ".config") / "VRCX" / "VRCX.sqlite3"

log = logging.getLogger("agent")


def vrcx_cookies(db: Path) -> dict[str, str] | None:
    try:
        con = sqlite3.connect(f"file:{db.as_posix()}?mode=ro", uri=True, timeout=5)
        try:
            row = con.execute("SELECT value FROM cookies WHERE key = 'default'").fetchone()
        finally:
            con.close()
        cookies = json.loads(base64.b64decode(row[0])) if row else []
    except (sqlite3.Error, ValueError) as e:
        log.warning("VRCX db: %r", e)
        return None
    found = {c.get("Name"): c.get("Value") for c in cookies
             if "vrchat" in (c.get("Domain") or "") and c.get("Name") in ("auth", "twoFactorAuth")}
    return found if found.get("auth") else None


class Agent:
    def __init__(self, cfg: dict[str, Any]):
        self.server = cfg["server"].rstrip("/") + "/agent/"
        self.headers = {"Authorization": f"Bearer {cfg['key']}"}
        self.db = Path(cfg.get("vrcxDb") or VRCX_DB)
        self.queue: asyncio.Queue[Event] = asyncio.Queue(maxsize=200)
        self.warned = False
        self.watcher = Watcher(lambda: vrcx_cookies(self.db), self.emit, self.expired)

    async def emit(self, e: Event) -> None:
        if self.queue.full():
            self.queue.get_nowait()
        self.queue.put_nowait(e)

    async def expired(self) -> bool:
        if not self.warned:
            self.warned = True
            log.warning("no VRCX session")
            await self.emit(Event("sessionExpired", "Session expired", "Sign in to VRCX."))
        return True

    async def post(self, http: aiohttp.ClientSession, path: str, body: dict[str, Any]) -> int:
        async with http.post(self.server + path, json=body, headers=self.headers,
                             timeout=aiohttp.ClientTimeout(total=20)) as r:
            return r.status

    async def sender(self, http: aiohttp.ClientSession) -> None:
        while True:
            e = await self.queue.get()
            for delay in (0, 5, 15, 30, 60):
                await asyncio.sleep(delay)
                try:
                    status = await self.post(http, "event", e.to_json())
                except (aiohttp.ClientError, asyncio.TimeoutError) as err:
                    log.warning("server unreachable: %r", err)
                    continue
                if status == 401:
                    log.error("key rejected; run --setup")
                if status < 500:
                    break
            log.info("sent: %s", e.pref or "event")

    async def heartbeat(self, http: aiohttp.ClientSession) -> None:
        last, sent_at = None, 0.0
        while True:
            if self.watcher.connected:
                self.warned = False
            body = {"user": self.watcher.user, "connected": self.watcher.connected}
            now = asyncio.get_running_loop().time()
            if body != last or now - sent_at >= 60:
                try:
                    if await self.post(http, "heartbeat", body) == 401:
                        log.error("key rejected; run --setup")
                    last, sent_at = body, now
                except (aiohttp.ClientError, asyncio.TimeoutError) as err:
                    log.warning("heartbeat failed: %r", err)
                    sent_at = now
            await asyncio.sleep(2)

    async def run(self) -> None:
        log.info("VRCX db: %s", self.db)
        self.watcher.start()
        async with aiohttp.ClientSession() as http:
            await asyncio.gather(self.sender(http), self.heartbeat(http))


def setup(cfg: dict[str, Any]) -> None:
    server = input(f"Server [{cfg.get('server', '')}]: ").strip() or cfg.get("server", "")
    if not server.startswith(("http://", "https://")):
        sys.exit("Invalid URL.")
    password = getpass.getpass("Password: ")
    name = input(f"Name [{socket.gethostname()}]: ").strip() or socket.gethostname()

    async def register() -> tuple[int, dict[str, Any]]:
        async with aiohttp.ClientSession() as http:
            async with http.post(server.rstrip("/") + "/agent/register", json={"serverPassword": password, "name": name},
                                 timeout=aiohttp.ClientTimeout(total=20)) as r:
                return r.status, await r.json(content_type=None)

    try:
        status, body = asyncio.run(register())
    except (aiohttp.ClientError, asyncio.TimeoutError, ValueError) as e:
        sys.exit(f"Unreachable: {e!r}")
    if status != 200:
        sys.exit(f"Refused: {(body or {}).get('error', status)}")
    cfg.update(server=server, key=body["key"])
    CONFIG.write_text(json.dumps(cfg, indent=2))
    print("Paired." if vrcx_cookies(Path(cfg.get("vrcxDb") or VRCX_DB)) else "Paired. No VRCX session yet.")


def main() -> None:
    parser = argparse.ArgumentParser(description="VRCApp push agent")
    parser.add_argument("--setup", action="store_true", help="pair with the server")
    parser.add_argument("-v", "--verbose", action="store_true")
    args = parser.parse_args()
    cfg = json.loads(CONFIG.read_text()) if CONFIG.exists() else {}
    if args.setup:
        return setup(cfg)
    if not cfg.get("key"):
        sys.exit("Not paired. Run with --setup.")
    handlers = [logging.FileHandler(HERE / "agent.log", encoding="utf-8")]
    if sys.stderr:
        handlers.append(logging.StreamHandler())
    logging.basicConfig(level=logging.DEBUG if args.verbose else logging.INFO, handlers=handlers,
                        format="%(asctime)s %(levelname)s %(message)s", datefmt="%Y-%m-%d %H:%M:%S")
    try:
        asyncio.run(Agent(cfg).run())
    except KeyboardInterrupt:
        pass


if __name__ == "__main__":
    main()
