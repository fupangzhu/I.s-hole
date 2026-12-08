#!/usr/bin/env python3
"""
I’s hole - LAN Liquid Glass Paste Board + MCP Server
Zero external dependencies (Python 3.9+ standard library only).
Supports:
  - SQLite message & file sharing with 6-digit passcode auth
  - Snapshot export/import (deduplicated) for seamless host takeover
  - Handoff notifications so connected clients auto-follow a new host
  - LAN UDP peer discovery (address/hostname only, never broadcasts passcode)
  - Streamable HTTP MCP endpoint (/mcp)
"""

import argparse
import base64
import json
import mimetypes
import os
import platform
import re
import secrets
import socket
import sqlite3
import sys
import threading
import time
import urllib.error
import urllib.parse
import urllib.request
import uuid
from datetime import datetime
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

BASE_DIR = Path(__file__).resolve().parent
DATA_DIR = BASE_DIR / "data"
UPLOAD_DIR = DATA_DIR / "uploads"
DB_PATH = DATA_DIR / "board.db"
CONFIG_PATH = DATA_DIR / "config.json"
INDEX_PATH = BASE_DIR / "index.html"

HOST = os.environ.get("PASTE_BOARD_HOST", "0.0.0.0")
PORT = int(os.environ.get("PASTE_BOARD_PORT", "8765"))
DISCOVERY_PORT = int(os.environ.get("PASTE_BOARD_DISCOVERY_PORT", "8766"))
MAX_UPLOAD_BYTES = 20 * 1024 * 1024  # 20 MB
MAX_IMPORT_BYTES = 80 * 1024 * 1024  # 80 MB snapshot limit
HANDOFF_TTL_SEC = 300
PEER_TTL_SEC = 15

DB_LOCK = threading.Lock()
STATE_LOCK = threading.Lock()
MCP_SESSION_ID = str(uuid.uuid4())
SERVER_INSTANCE = None
HANDOFF_TARGET = None  # {"url": ..., "host": ..., "at": float}
DISCOVERED_PEERS = {}  # key: "ip:port" -> dict


def detect_platform_label() -> str:
    sys_name = platform.system().lower()
    if sys_name == "darwin":
        return "Mac"
    if sys_name == "windows":
        return "Windows"
    return "Linux"


HOST_PLATFORM = detect_platform_label()


def detect_lan_ip() -> str:
    # Prefer real LAN IPv4 from ifconfig on macOS/Linux (skip loopback, link-local, 198.18.x TUN proxy)
    try:
        import subprocess
        out = subprocess.check_output(["ifconfig"], text=True, timeout=2)
        candidates = re.findall(r"inet (\d+\.\d+\.\d+\.\d+)\s+netmask", out)
        for ip in candidates:
            if ip.startswith(("127.", "169.254.", "198.18.", "198.19.")):
                continue
            return ip
    except Exception:
        pass
    try:
        s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        s.connect(("10.255.255.255", 1))
        ip = s.getsockname()[0]
        s.close()
        if not ip.startswith(("198.18.", "198.19.")):
            return ip
    except Exception:
        pass
    try:
        for info in socket.getaddrinfo(socket.gethostname(), None, socket.AF_INET):
            ip = info[4][0]
            if not ip.startswith(("127.", "169.254.", "198.18.", "198.19.")):
                return ip
    except Exception:
        pass
    return "127.0.0.1"


LAN_IP = detect_lan_ip()
HOSTNAME = socket.gethostname()


def load_or_create_config() -> dict:
    DATA_DIR.mkdir(parents=True, exist_ok=True)
    UPLOAD_DIR.mkdir(parents=True, exist_ok=True)
    if CONFIG_PATH.exists():
        try:
            cfg = json.loads(CONFIG_PATH.read_text(encoding="utf-8"))
            if cfg.get("passcode"):
                return cfg
        except Exception:
            pass
    passcode = "".join(secrets.choice("0123456789") for _ in range(6))
    cfg = {
        "passcode": passcode,
        "created_at": datetime.now().isoformat(timespec="seconds"),
    }
    CONFIG_PATH.write_text(json.dumps(cfg, indent=2, ensure_ascii=False), encoding="utf-8")
    return cfg


CONFIG = load_or_create_config()
PASSCODE = os.environ.get("PASTE_BOARD_PASSCODE", CONFIG["passcode"])


def get_db() -> sqlite3.Connection:
    conn = sqlite3.connect(str(DB_PATH))
    conn.row_factory = sqlite3.Row
    return conn


def init_db():
    DATA_DIR.mkdir(parents=True, exist_ok=True)
    UPLOAD_DIR.mkdir(parents=True, exist_ok=True)
    with DB_LOCK:
        conn = get_db()
        conn.execute(
            """
            CREATE TABLE IF NOT EXISTS messages (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                sender TEXT NOT NULL,
                sender_ip TEXT NOT NULL,
                content TEXT NOT NULL DEFAULT '',
                file_name TEXT,
                stored_name TEXT,
                file_mime TEXT,
                file_size INTEGER DEFAULT 0,
                pinned INTEGER NOT NULL DEFAULT 0,
                created_at TEXT NOT NULL
            )
            """
        )
        conn.commit()
        conn.close()


def row_to_dict(row: sqlite3.Row) -> dict:
    d = dict(row)
    d["pinned"] = bool(d["pinned"])
    if d.get("stored_name"):
        d["file_url"] = f"/api/files/{urllib.parse.quote(d['stored_name'])}"
        d["is_image"] = bool(d.get("file_mime") and d["file_mime"].startswith("image/"))
    else:
        d["file_url"] = None
        d["is_image"] = False
    return d


def infer_device_label(client_ip: str) -> str:
    if client_ip in ("127.0.0.1", "::1", LAN_IP):
        return HOST_PLATFORM
    return "Windows" if HOST_PLATFORM == "Mac" else "Mac"


def list_messages(since_id: int = 0, query: str = "", limit: int = 200) -> list:
    with DB_LOCK:
        conn = get_db()
        if query:
            like = f"%{query}%"
            rows = conn.execute(
                """
                SELECT * FROM messages
                WHERE content LIKE ? OR file_name LIKE ? OR sender LIKE ?
                ORDER BY id ASC LIMIT ?
                """,
                (like, like, like, limit),
            ).fetchall()
        elif since_id > 0:
            rows = conn.execute(
                "SELECT * FROM messages WHERE id > ? ORDER BY id ASC LIMIT ?",
                (since_id, limit),
            ).fetchall()
        else:
            rows = conn.execute(
                """
                SELECT * FROM (
                    SELECT * FROM messages ORDER BY id DESC LIMIT ?
                ) ORDER BY id ASC
                """,
                (limit,),
            ).fetchall()
        conn.close()
    return [row_to_dict(r) for r in rows]


def create_message(
    sender: str,
    sender_ip: str,
    content: str = "",
    file_name: str = None,
    stored_name: str = None,
    file_mime: str = None,
    file_size: int = 0,
) -> dict:
    now = datetime.now().strftime("%Y-%m-%d %H:%M:%S")
    with DB_LOCK:
        conn = get_db()
        cur = conn.execute(
            """
            INSERT INTO messages (sender, sender_ip, content, file_name, stored_name, file_mime, file_size, pinned, created_at)
            VALUES (?, ?, ?, ?, ?, ?, ?, 0, ?)
            """,
            (sender, sender_ip, content, file_name, stored_name, file_mime, file_size, now),
        )
        msg_id = cur.lastrowid
        conn.commit()
        row = conn.execute("SELECT * FROM messages WHERE id = ?", (msg_id,)).fetchone()
        conn.close()
    return row_to_dict(row)


def toggle_pin(msg_id: int):
    with DB_LOCK:
        conn = get_db()
        row = conn.execute("SELECT pinned FROM messages WHERE id = ?", (msg_id,)).fetchone()
        if not row:
            conn.close()
            return None
        new_val = 0 if row["pinned"] else 1
        conn.execute("UPDATE messages SET pinned = ? WHERE id = ?", (new_val, msg_id))
        conn.commit()
        updated = conn.execute("SELECT * FROM messages WHERE id = ?", (msg_id,)).fetchone()
        conn.close()
    return row_to_dict(updated)


def delete_message(msg_id: int) -> bool:
    with DB_LOCK:
        conn = get_db()
        row = conn.execute("SELECT stored_name FROM messages WHERE id = ?", (msg_id,)).fetchone()
        if not row:
            conn.close()
            return False
        stored_name = row["stored_name"]
        conn.execute("DELETE FROM messages WHERE id = ?", (msg_id,))
        conn.commit()
        conn.close()
    if stored_name:
        f = UPLOAD_DIR / stored_name
        if f.exists():
            try:
                f.unlink()
            except Exception:
                pass
    return True


def clear_messages(include_pinned: bool = False) -> int:
    with DB_LOCK:
        conn = get_db()
        if include_pinned:
            rows = conn.execute("SELECT stored_name FROM messages WHERE stored_name IS NOT NULL").fetchall()
            cur = conn.execute("DELETE FROM messages")
        else:
            rows = conn.execute(
                "SELECT stored_name FROM messages WHERE pinned = 0 AND stored_name IS NOT NULL"
            ).fetchall()
            cur = conn.execute("DELETE FROM messages WHERE pinned = 0")
        count = cur.rowcount
        conn.commit()
        conn.close()
    for r in rows:
        f = UPLOAD_DIR / r["stored_name"]
        if f.exists():
            try:
                f.unlink()
            except Exception:
                pass
    return count


def sanitize_filename(name: str) -> str:
    name = os.path.basename(name or "file")
    name = re.sub(r"[^\w.\-\u4e00-\u9fff]+", "_", name).strip("._")
    return name or "file"


def sanitize_stored_name(name: str) -> str:
    if not name or "/" in name or "\\" in name or ".." in name:
        return ""
    return os.path.basename(name)


def export_snapshot(limit: int = 500) -> dict:
    with DB_LOCK:
        conn = get_db()
        rows = conn.execute(
            """
            SELECT * FROM (
                SELECT * FROM messages ORDER BY id DESC LIMIT ?
            ) ORDER BY id ASC
            """,
            (limit,),
        ).fetchall()
        conn.close()

    messages = []
    files = {}
    total_file_bytes = 0
    for r in rows:
        d = dict(r)
        d["pinned"] = bool(d["pinned"])
        messages.append(d)
        stored = sanitize_stored_name(d.get("stored_name") or "")
        if stored and stored not in files:
            fpath = UPLOAD_DIR / stored
            if fpath.exists() and fpath.is_file():
                fsize = fpath.stat().st_size
                if fsize <= MAX_UPLOAD_BYTES and total_file_bytes + fsize <= MAX_IMPORT_BYTES // 2:
                    files[stored] = base64.b64encode(fpath.read_bytes()).decode("ascii")
                    total_file_bytes += fsize

    return {
        "version": 1,
        "exported_at": datetime.now().isoformat(timespec="seconds"),
        "host": HOSTNAME,
        "platform": HOST_PLATFORM,
        "lan_ip": detect_lan_ip(),
        "port": PORT,
        "messages": messages,
        "files": files,
    }


def import_snapshot(payload: dict) -> dict:
    init_db()
    messages = payload.get("messages") or []
    files = payload.get("files") or {}

    saved_files = 0
    for raw_name, b64_data in files.items():
        stored = sanitize_stored_name(str(raw_name))
        if not stored or not isinstance(b64_data, str):
            continue
        target = UPLOAD_DIR / stored
        if not target.exists():
            try:
                raw = base64.b64decode(b64_data.encode("ascii"), validate=False)
                if len(raw) <= MAX_UPLOAD_BYTES:
                    target.write_bytes(raw)
                    saved_files += 1
            except Exception:
                continue

    imported = 0
    skipped = 0
    with DB_LOCK:
        conn = get_db()
        existing = set()
        for row in conn.execute(
            "SELECT sender, content, file_name, stored_name, file_size, created_at FROM messages"
        ).fetchall():
            existing.add(
                (
                    row["sender"],
                    row["content"] or "",
                    row["file_name"] or "",
                    row["stored_name"] or "",
                    int(row["file_size"] or 0),
                    row["created_at"],
                )
            )

        for m in messages:
            if not isinstance(m, dict):
                continue
            sender = str(m.get("sender") or "Unknown")[:32]
            sender_ip = str(m.get("sender_ip") or "0.0.0.0")[:64]
            content = str(m.get("content") or "")
            file_name = m.get("file_name")
            stored_name = sanitize_stored_name(str(m.get("stored_name") or "")) or None
            file_mime = m.get("file_mime")
            file_size = int(m.get("file_size") or 0)
            pinned = 1 if m.get("pinned") else 0
            created_at = str(m.get("created_at") or datetime.now().strftime("%Y-%m-%d %H:%M:%S"))

            sig = (sender, content, file_name or "", stored_name or "", file_size, created_at)
            if sig in existing:
                skipped += 1
                continue
            conn.execute(
                """
                INSERT INTO messages (sender, sender_ip, content, file_name, stored_name, file_mime, file_size, pinned, created_at)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
                """,
                (sender, sender_ip, content, file_name, stored_name, file_mime, file_size, pinned, created_at),
            )
            existing.add(sig)
            imported += 1

        conn.commit()
        conn.close()

    return {"imported": imported, "skipped": skipped, "files": saved_files}


def get_active_handoff():
    global HANDOFF_TARGET
    with STATE_LOCK:
        if not HANDOFF_TARGET:
            return None
        if time.time() - HANDOFF_TARGET.get("at", 0) > HANDOFF_TTL_SEC:
            HANDOFF_TARGET = None
            return None
        return dict(HANDOFF_TARGET)


def set_active_handoff(url: str, host: str = "") -> dict:
    global HANDOFF_TARGET
    info = {"url": url, "host": host, "at": time.time()}
    with STATE_LOCK:
        HANDOFF_TARGET = info
    return dict(info)


def build_beacon_packet() -> bytes:
    ip = detect_lan_ip()
    pkt = {
        "service": "lan-paste-board",
        "type": "beacon",
        "host": HOSTNAME,
        "platform": HOST_PLATFORM,
        "ip": ip,
        "port": PORT,
        "ts": int(time.time()),
    }
    return json.dumps(pkt, ensure_ascii=False).encode("utf-8")


def record_peer(pkt: dict, src_ip: str):
    if pkt.get("service") != "lan-paste-board" or pkt.get("type") != "beacon":
        return
    ip = str(pkt.get("ip") or src_ip).strip()
    if not ip or ip.startswith(("127.", "169.254.", "198.18.", "198.19.")):
        ip = src_ip
    if not ip or ip.startswith("127."):
        return
    try:
        port = int(pkt.get("port") or 8765)
    except Exception:
        port = 8765
    key = f"{ip}:{port}"
    with STATE_LOCK:
        DISCOVERED_PEERS[key] = {
            "host": str(pkt.get("host") or ip)[:64],
            "platform": str(pkt.get("platform") or "Host")[:16],
            "ip": ip,
            "port": port,
            "url": f"http://{ip}:{port}/",
            "last_seen": time.time(),
        }


def get_discovered_peers() -> list:
    now = time.time()
    self_ip = detect_lan_ip()
    peers = []
    with STATE_LOCK:
        stale = [k for k, v in DISCOVERED_PEERS.items() if now - v.get("last_seen", 0) > PEER_TTL_SEC]
        for k in stale:
            DISCOVERED_PEERS.pop(k, None)
        for v in DISCOVERED_PEERS.values():
            item = dict(v)
            item["is_self"] = (item["ip"] == self_ip and item["port"] == PORT)
            item.pop("last_seen", None)
            peers.append(item)

    if HOST == "0.0.0.0" and self_ip != "127.0.0.1" and not any(p["is_self"] for p in peers):
        peers.insert(
            0,
            {
                "host": HOSTNAME,
                "platform": HOST_PLATFORM,
                "ip": self_ip,
                "port": PORT,
                "url": f"http://{self_ip}:{PORT}/",
                "is_self": True,
            },
        )
    peers.sort(key=lambda x: (not x["is_self"], x["host"].lower(), x["ip"]))
    return peers


def _broadcast_targets(lan_ip: str) -> list:
    targets = ["255.255.255.255"]
    parts = lan_ip.split(".")
    if len(parts) == 4 and lan_ip != "127.0.0.1":
        targets.append(f"{parts[0]}.{parts[1]}.{parts[2]}.255")
    return targets


def start_udp_discovery_threads():
    if HOST != "0.0.0.0":
        return

    def listener():
        sock = None
        try:
            sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
            sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
            if hasattr(socket, "SO_REUSEPORT"):
                try:
                    sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEPORT, 1)
                except OSError:
                    pass
            sock.bind(("", DISCOVERY_PORT))
            sock.settimeout(2.0)
            while True:
                try:
                    data, addr = sock.recvfrom(4096)
                except socket.timeout:
                    continue
                except OSError:
                    break
                try:
                    pkt = json.loads(data.decode("utf-8", errors="ignore"))
                except Exception:
                    continue
                if not isinstance(pkt, dict) or pkt.get("service") != "lan-paste-board":
                    continue
                if pkt.get("type") == "discover":
                    try:
                        sock.sendto(build_beacon_packet(), addr)
                    except OSError:
                        pass
                elif pkt.get("type") == "beacon":
                    record_peer(pkt, addr[0])
        except OSError as e:
            print(f"[DISCOVERY] listener skipped: {e}", flush=True)
        finally:
            if sock:
                try:
                    sock.close()
                except Exception:
                    pass

    def broadcaster():
        sock = None
        try:
            sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
            sock.setsockopt(socket.SOL_SOCKET, socket.SO_BROADCAST, 1)
            while True:
                pkt = build_beacon_packet()
                for dst in _broadcast_targets(detect_lan_ip()):
                    try:
                        sock.sendto(pkt, (dst, DISCOVERY_PORT))
                    except OSError:
                        pass
                time.sleep(3.0)
        except OSError:
            pass
        finally:
            if sock:
                try:
                    sock.close()
                except Exception:
                    pass

    threading.Thread(target=listener, daemon=True, name="udp-discovery-listen").start()
    threading.Thread(target=broadcaster, daemon=True, name="udp-discovery-beacon").start()


def discover_lan_peers_once(timeout_sec: float = 1.2) -> list:
    found = {}
    sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    try:
        sock.setsockopt(socket.SOL_SOCKET, socket.SO_BROADCAST, 1)
        sock.settimeout(0.2)
        probe = json.dumps({"service": "lan-paste-board", "type": "discover"}).encode("utf-8")
        for dst in _broadcast_targets(detect_lan_ip()):
            try:
                sock.sendto(probe, (dst, DISCOVERY_PORT))
            except OSError:
                pass
        deadline = time.time() + timeout_sec
        while time.time() < deadline:
            try:
                data, addr = sock.recvfrom(4096)
            except socket.timeout:
                continue
            except OSError:
                break
            try:
                pkt = json.loads(data.decode("utf-8", errors="ignore"))
            except Exception:
                continue
            if isinstance(pkt, dict) and pkt.get("service") == "lan-paste-board" and pkt.get("type") == "beacon":
                ip = str(pkt.get("ip") or addr[0])
                port = int(pkt.get("port") or 8765)
                found[f"{ip}:{port}"] = {
                    "host": str(pkt.get("host") or ip)[:64],
                    "platform": str(pkt.get("platform") or "Host")[:16],
                    "ip": ip,
                    "port": port,
                    "url": f"http://{ip}:{port}/",
                }
    finally:
        sock.close()
    return sorted(found.values(), key=lambda x: (x["host"].lower(), x["ip"]))


def sync_from_remote_host(source_url: str, key: str = "") -> dict:
    parsed = urllib.parse.urlparse(source_url.strip())
    if parsed.scheme not in ("http", "https") or not parsed.netloc:
        raise ValueError("Invalid source URL")
    qs = urllib.parse.parse_qs(parsed.query)
    token = key.strip() or (qs.get("key") or [""])[0].strip()
    export_url = f"{parsed.scheme}://{parsed.netloc}/api/export"
    headers = {"Accept": "application/json"}
    if token:
        headers["X-Board-Key"] = token
    req = urllib.request.Request(export_url, headers=headers, method="GET")
    with urllib.request.urlopen(req, timeout=15) as resp:
        payload = json.loads(resp.read().decode("utf-8"))
    return import_snapshot(payload)


def notify_remote_handoff(source_url: str, new_url: str, key: str = "") -> bool:
    parsed = urllib.parse.urlparse(source_url.strip())
    if parsed.scheme not in ("http", "https") or not parsed.netloc:
        return False
    qs = urllib.parse.parse_qs(parsed.query)
    token = key.strip() or (qs.get("key") or [""])[0].strip()
    handoff_url = f"{parsed.scheme}://{parsed.netloc}/api/handoff"
    headers = {"Content-Type": "application/json"}
    if token:
        headers["X-Board-Key"] = token
    body = json.dumps({"url": new_url, "host": HOSTNAME, "platform": HOST_PLATFORM}).encode("utf-8")
    req = urllib.request.Request(handoff_url, data=body, headers=headers, method="POST")
    try:
        with urllib.request.urlopen(req, timeout=4) as resp:
            return resp.status == 200
    except Exception:
        return False


class PasteBoardHandler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, fmt, *args):
        try:
            print(f"[BOARD] {self.client_address[0]} - {fmt % args}", flush=True)
        except OSError:
            pass

    def _send_json(self, code: int, payload, extra_headers=None):
        body = json.dumps(payload, ensure_ascii=False).encode("utf-8")
        self.send_response(code)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store")
        if extra_headers:
            for k, v in extra_headers.items():
                self.send_header(k, v)
        self.end_headers()
        self.wfile.write(body)

    def _send_bytes(self, code: int, data: bytes, content_type: str, extra_headers=None):
        self.send_response(code)
        self.send_header("Content-Type", content_type)
        self.send_header("Content-Length", str(len(data)))
        if extra_headers:
            for k, v in extra_headers.items():
                self.send_header(k, v)
        self.end_headers()
        self.wfile.write(data)

    def _check_board_auth(self, parsed_url) -> bool:
        key = self.headers.get("X-Board-Key", "").strip()
        if not key:
            auth = self.headers.get("Authorization", "")
            if auth.lower().startswith("bearer "):
                key = auth[7:].strip()
        if not key:
            qs = urllib.parse.parse_qs(parsed_url.query)
            key = (qs.get("key") or [""])[0].strip()
        return secrets.compare_digest(key, PASSCODE)

    def _read_body(self, max_bytes=MAX_UPLOAD_BYTES) -> bytes:
        length = int(self.headers.get("Content-Length", "0") or "0")
        if length > max_bytes:
            raise ValueError(f"Payload too large (max {max_bytes // (1024 * 1024)} MB)")
        if length <= 0:
            return b""
        return self.rfile.read(length)

    def do_GET(self):
        parsed = urllib.parse.urlparse(self.path)
        path = parsed.path

        if path in ("/", "/index.html"):
            if not INDEX_PATH.exists():
                self._send_json(500, {"error": "index.html not found"})
                return
            html = INDEX_PATH.read_bytes()
            self._send_bytes(200, html, "text/html; charset=utf-8", {"Cache-Control": "no-cache"})
            return

        if path == "/manifest.json":
            manifest = {
                "name": "I’s hole",
                "short_name": "I’s hole",
                "start_url": "/",
                "display": "standalone",
                "background_color": "#0b0e16",
                "theme_color": "#0b0e16",
                "icons": [
                    {"src": "/icon.svg", "sizes": "any", "type": "image/svg+xml", "purpose": "any maskable"}
                ],
            }
            self._send_json(200, manifest)
            return

        if path == "/icon.svg":
            svg = (
                '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 128 128">'
                '<defs>'
                '<linearGradient id="bg" x1="0" y1="0" x2="1" y2="1">'
                '<stop offset="0%" stop-color="#38bdf8"/>'
                '<stop offset="50%" stop-color="#6366f1"/>'
                '<stop offset="100%" stop-color="#0f172a"/>'
                '</linearGradient>'
                '<linearGradient id="gl" x1="0" y1="0" x2="0" y2="1">'
                '<stop offset="0%" stop-color="#ffffff" stop-opacity="0.55"/>'
                '<stop offset="100%" stop-color="#ffffff" stop-opacity="0.08"/>'
                '</linearGradient>'
                '</defs>'
                '<rect width="128" height="128" rx="30" fill="url(#bg)"/>'
                '<rect x="18" y="20" width="92" height="88" rx="22" fill="url(#gl)" stroke="#ffffff" stroke-opacity="0.45" stroke-width="2"/>'
                '<rect x="34" y="42" width="60" height="10" rx="5" fill="#ffffff" fill-opacity="0.9"/>'
                '<rect x="34" y="60" width="44" height="10" rx="5" fill="#ffffff" fill-opacity="0.72"/>'
                '<circle cx="84" cy="82" r="10" fill="#34d399"/>'
                '</svg>'
            ).encode("utf-8")
            self._send_bytes(200, svg, "image/svg+xml; charset=utf-8", {"Cache-Control": "public, max-age=86400"})
            return

        if path == "/health":
            self._send_json(
                200,
                {
                    "ok": True,
                    "service": "lan-paste-board",
                    "host": HOSTNAME,
                    "platform": HOST_PLATFORM,
                    "lan_ip": detect_lan_ip(),
                    "port": PORT,
                    "bind_host": HOST,
                },
            )
            return

        if path == "/mcp":
            self.send_response(405)
            self.send_header("Allow", "POST, DELETE")
            self.send_header("Content-Length", "0")
            self.end_headers()
            return

        if path == "/api/whoami":
            ip = self.client_address[0]
            interface_ip = self.connection.getsockname()[0]
            host_ip = detect_lan_ip() if interface_ip == "127.0.0.1" else interface_ip
            auth_ok = self._check_board_auth(parsed)
            payload = {
                "ip": ip,
                "device": infer_device_label(ip),
                "host_name": HOSTNAME,
                "host_platform": HOST_PLATFORM,
                "is_local_host": ip in ("127.0.0.1", "::1"),
                "lan_ip": host_ip,
                "port": PORT,
                "auth_ok": auth_ok,
            }
            if auth_ok:
                origin = f"http://{host_ip}:{PORT}"
                payload["windows_url"] = f"{origin}/?{urllib.parse.urlencode({'key': PASSCODE})}"
                payload["mcp_url"] = f"{origin}/mcp"
                handoff = get_active_handoff()
                if handoff:
                    payload["handoff"] = handoff
            self._send_json(200, payload)
            return

        if path == "/api/peers":
            if not self._check_board_auth(parsed):
                self._send_json(401, {"error": "invalid_passcode"})
                return
            qs = urllib.parse.parse_qs(parsed.query)
            if (qs.get("refresh") or ["0"])[0] == "1":
                for peer in discover_lan_peers_once(0.7):
                    record_peer(
                        {
                            "service": "lan-paste-board",
                            "type": "beacon",
                            "host": peer["host"],
                            "platform": peer["platform"],
                            "ip": peer["ip"],
                            "port": peer["port"],
                        },
                        peer["ip"],
                    )
            self._send_json(200, {"peers": get_discovered_peers()})
            return

        if path == "/api/export":
            if not self._check_board_auth(parsed):
                self._send_json(401, {"error": "invalid_passcode"})
                return
            self._send_json(200, export_snapshot())
            return

        if path == "/api/messages":
            if not self._check_board_auth(parsed):
                self._send_json(401, {"error": "invalid_passcode"})
                return
            qs = urllib.parse.parse_qs(parsed.query)
            since_id = int((qs.get("since_id") or ["0"])[0] or "0")
            q = (qs.get("q") or [""])[0].strip()
            msgs = list_messages(since_id=since_id, query=q)
            resp = {"messages": msgs, "server_time": int(time.time())}
            handoff = get_active_handoff()
            if handoff:
                resp["handoff"] = handoff
            self._send_json(200, resp)
            return

        if path.startswith("/api/files/"):
            if not self._check_board_auth(parsed):
                self._send_json(401, {"error": "invalid_passcode"})
                return
            stored = sanitize_stored_name(urllib.parse.unquote(path[len("/api/files/") :]))
            if not stored:
                self._send_json(400, {"error": "invalid filename"})
                return
            fpath = UPLOAD_DIR / stored
            if not fpath.exists() or not fpath.is_file():
                self._send_json(404, {"error": "file not found"})
                return
            mime, _ = mimetypes.guess_type(str(fpath))
            mime = mime or "application/octet-stream"
            data = fpath.read_bytes()
            qs = urllib.parse.parse_qs(parsed.query)
            extra = {"Cache-Control": "private, max-age=3600"}
            if (qs.get("download") or ["0"])[0] == "1":
                extra["Content-Disposition"] = f'attachment; filename="{stored}"'
            self._send_bytes(200, data, mime, extra)
            return

        self._send_json(404, {"error": "not found"})

    def do_POST(self):
        parsed = urllib.parse.urlparse(self.path)
        path = parsed.path

        if path == "/mcp":
            self._handle_mcp()
            return

        if not self._check_board_auth(parsed):
            self._send_json(401, {"error": "invalid_passcode"})
            return

        if path == "/api/messages":
            try:
                raw = self._read_body(2 * 1024 * 1024)
                body = json.loads(raw.decode("utf-8")) if raw else {}
            except Exception as e:
                self._send_json(400, {"error": str(e)})
                return

            content = str(body.get("content", ""))
            if not content.strip():
                self._send_json(400, {"error": "content is empty"})
                return

            ip = self.client_address[0]
            sender = str(body.get("sender") or infer_device_label(ip)).strip()[:32]
            msg = create_message(sender=sender, sender_ip=ip, content=content)
            self._send_json(201, {"message": msg})
            return

        if path == "/api/upload":
            try:
                data = self._read_body(MAX_UPLOAD_BYTES)
            except ValueError as e:
                self._send_json(413, {"error": str(e)})
                return
            if not data:
                self._send_json(400, {"error": "empty file"})
                return

            raw_name = urllib.parse.unquote(self.headers.get("X-File-Name", "upload.bin"))
            clean_name = sanitize_filename(raw_name)
            mime = self.headers.get("X-File-Mime") or mimetypes.guess_type(clean_name)[0] or "application/octet-stream"
            ext = Path(clean_name).suffix
            stored_name = f"{int(time.time())}_{secrets.token_hex(4)}{ext}"
            (UPLOAD_DIR / stored_name).write_bytes(data)

            ip = self.client_address[0]
            sender = urllib.parse.unquote(self.headers.get("X-Sender", "")).strip()[:32] or infer_device_label(ip)
            note = urllib.parse.unquote(self.headers.get("X-Caption", "")).strip()

            msg = create_message(
                sender=sender,
                sender_ip=ip,
                content=note,
                file_name=clean_name,
                stored_name=stored_name,
                file_mime=mime,
                file_size=len(data),
            )
            self._send_json(201, {"message": msg})
            return

        if path == "/api/import":
            try:
                raw = self._read_body(MAX_IMPORT_BYTES)
                body = json.loads(raw.decode("utf-8")) if raw else {}
            except Exception as e:
                self._send_json(400, {"error": str(e)})
                return
            result = import_snapshot(body)
            self._send_json(200, result)
            return

        if path == "/api/handoff":
            try:
                raw = self._read_body(16 * 1024)
                body = json.loads(raw.decode("utf-8")) if raw else {}
            except Exception as e:
                self._send_json(400, {"error": str(e)})
                return
            target_url = str(body.get("url") or "").strip()
            t_parsed = urllib.parse.urlparse(target_url)
            if t_parsed.scheme not in ("http", "https") or not t_parsed.netloc:
                self._send_json(400, {"error": "invalid target url"})
                return
            host_label = str(body.get("host") or t_parsed.hostname or "")[:64]
            info = set_active_handoff(target_url, host_label)
            self._send_json(200, {"ok": True, "handoff": info})
            return

        if path == "/api/shutdown":
            # Only allow loopback local client to gracefully stop local host server
            if self.client_address[0] not in ("127.0.0.1", "::1"):
                self._send_json(403, {"error": "loopback only"})
                return
            self._send_json(200, {"ok": True, "stopping": True})
            if SERVER_INSTANCE is not None:
                threading.Thread(target=SERVER_INSTANCE.shutdown, daemon=True).start()
            return

        if path == "/api/clear":
            try:
                raw = self._read_body(16 * 1024)
                body = json.loads(raw.decode("utf-8")) if raw else {}
            except Exception:
                body = {}
            include_pinned = bool(body.get("include_pinned", False))
            removed = clear_messages(include_pinned=include_pinned)
            self._send_json(200, {"removed": removed})
            return

        self._send_json(404, {"error": "not found"})

    def do_PATCH(self):
        parsed = urllib.parse.urlparse(self.path)
        if not self._check_board_auth(parsed):
            self._send_json(401, {"error": "invalid_passcode"})
            return

        m = re.match(r"^/api/messages/(\d+)/pin$", parsed.path)
        if m:
            msg_id = int(m.group(1))
            updated = toggle_pin(msg_id)
            if not updated:
                self._send_json(404, {"error": "not found"})
                return
            self._send_json(200, {"message": updated})
            return

        self._send_json(404, {"error": "not found"})

    def do_DELETE(self):
        parsed = urllib.parse.urlparse(self.path)
        if parsed.path == "/mcp":
            self.send_response(200)
            self.send_header("Content-Length", "0")
            self.end_headers()
            return

        if not self._check_board_auth(parsed):
            self._send_json(401, {"error": "invalid_passcode"})
            return

        m = re.match(r"^/api/messages/(\d+)$", parsed.path)
        if m:
            msg_id = int(m.group(1))
            ok = delete_message(msg_id)
            if not ok:
                self._send_json(404, {"error": "not found"})
                return
            self._send_json(200, {"deleted": msg_id})
            return

        self._send_json(404, {"error": "not found"})

    def _handle_mcp(self):
        raw = self._read_body(1024 * 1024).decode("utf-8", errors="replace")
        auth = self.headers.get("Authorization", "<none>")
        origin = self.headers.get("Origin", "<none>")
        print(f"[MCP] POST /mcp from={self.client_address[0]} Origin={origin} Auth={'yes' if auth != '<none>' else 'no'} Body={raw[:240]}", flush=True)

        try:
            req = json.loads(raw) if raw else {}
        except Exception:
            self._send_json(400, {"error": "invalid json"})
            return

        method = req.get("method")
        req_id = req.get("id")

        if method == "initialize":
            version = req.get("params", {}).get("protocolVersion", "2025-03-26")
            self._send_json(
                200,
                {
                    "jsonrpc": "2.0",
                    "id": req_id,
                    "result": {
                        "protocolVersion": version,
                        "capabilities": {"tools": {}},
                        "serverInfo": {"name": "lan-paste-board", "version": "0.3.0"},
                    },
                },
                extra_headers={"Mcp-Session-Id": MCP_SESSION_ID},
            )
            return

        if method and method.startswith("notifications/"):
            self.send_response(202)
            self.send_header("Content-Length", "0")
            self.end_headers()
            return

        if method == "tools/list":
            self._send_json(
                200,
                {
                    "jsonrpc": "2.0",
                    "id": req_id,
                    "result": {
                        "tools": [
                            {
                                "name": "ping_mac",
                                "description": "Verify connectivity to the active I’s hole host MCP endpoint.",
                                "inputSchema": {"type": "object", "properties": {}},
                            },
                            {
                                "name": "read_board",
                                "description": "Read recent messages from I’s hole.",
                                "inputSchema": {
                                    "type": "object",
                                    "properties": {
                                        "limit": {"type": "integer", "description": "Max messages to return (default 10)"}
                                    },
                                },
                            },
                            {
                                "name": "post_board",
                                "description": "Post a text message onto I’s hole.",
                                "inputSchema": {
                                    "type": "object",
                                    "properties": {
                                        "content": {"type": "string", "description": "Text to post"},
                                        "sender": {"type": "string", "description": "Optional sender label"},
                                    },
                                    "required": ["content"],
                                },
                            },
                        ]
                    },
                },
            )
            return

        if method == "tools/call":
            params = req.get("params") or {}
            name = params.get("name")
            args = params.get("arguments") or {}

            if name == "ping_mac":
                text = f"pong from {HOST_PLATFORM} ({detect_lan_ip()}:{PORT})! Authorization header received: {'yes' if auth != '<none>' else 'no'}"
            elif name == "read_board":
                lim = min(max(int(args.get("limit", 10)), 1), 50)
                msgs = list_messages(limit=lim)
                lines = [f"#{m['id']} [{m['created_at']}] {m['sender']}: {m['content'] or m['file_name']}" for m in msgs]
                text = "\n".join(lines) if lines else "(board is empty)"
            elif name == "post_board":
                content = str(args.get("content", "")).strip()
                if not content:
                    text = "error: content is empty"
                else:
                    sender = str(args.get("sender") or infer_device_label(self.client_address[0]))
                    m = create_message(sender=sender, sender_ip=self.client_address[0], content=content)
                    text = f"Posted message #{m['id']} as {m['sender']}."
            else:
                self._send_json(
                    200,
                    {"jsonrpc": "2.0", "id": req_id, "error": {"code": -32602, "message": f"Unknown tool: {name}"}},
                )
                return

            self._send_json(
                200,
                {
                    "jsonrpc": "2.0",
                    "id": req_id,
                    "result": {"content": [{"type": "text", "text": text}]},
                },
            )
            return

        self._send_json(
            200,
            {"jsonrpc": "2.0", "id": req_id, "error": {"code": -32601, "message": f"Method not found: {method}"}},
        )


def run_cli_helpers(argv: list) -> bool:
    if not argv:
        return False
    parser = argparse.ArgumentParser(add_help=False)
    parser.add_argument("--discover", action="store_true")
    parser.add_argument("--timeout", type=float, default=1.2)
    parser.add_argument("--sync-from", dest="sync_from", default="")
    parser.add_argument("--key", default="")
    parser.add_argument("--handoff-to", dest="handoff_to", default="")
    args, _ = parser.parse_known_args(argv)

    if args.discover:
        peers = discover_lan_peers_once(args.timeout)
        print(json.dumps({"peers": peers}, ensure_ascii=False))
        return True

    if args.sync_from:
        result = sync_from_remote_host(args.sync_from, args.key)
        if args.handoff_to:
            result["handoff_notified"] = notify_remote_handoff(args.sync_from, args.handoff_to, args.key)
        print(json.dumps(result, ensure_ascii=False))
        return True

    if args.handoff_to:
        # Notify only (used after local host starts)
        src = os.environ.get("PASTE_BOARD_HANDOFF_SOURCE", "")
        ok = notify_remote_handoff(src, args.handoff_to, args.key) if src else False
        print(json.dumps({"handoff_notified": ok}, ensure_ascii=False))
        return True

    return False


def main():
    global SERVER_INSTANCE
    if run_cli_helpers(sys.argv[1:]):
        return
    init_db()
    start_udp_discovery_threads()
    server = ThreadingHTTPServer((HOST, PORT), PasteBoardHandler)
    SERVER_INSTANCE = server
    lan_ip = detect_lan_ip()
    print("=" * 60, flush=True)
    print("  I’s hole is running.", flush=True)
    print(f"  Mac URL:     http://127.0.0.1:{PORT}/?key={PASSCODE}", flush=True)
    print(f"  Windows URL: http://{lan_ip}:{PORT}/?key={PASSCODE}", flush=True)
    print(f"  MCP URL:     http://{lan_ip}:{PORT}/mcp", flush=True)
    print(f"  Passcode:    {PASSCODE}", flush=True)
    print(f"  Discovery:   UDP :{DISCOVERY_PORT}", flush=True)
    print("=" * 60, flush=True)
    try:
        server.serve_forever()
    finally:
        server.server_close()


if __name__ == "__main__":
    main()
