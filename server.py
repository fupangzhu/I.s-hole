#!/usr/bin/env python3
"""
LAN Paste Board + MCP Probe Server
Zero external dependencies (Python 3.9+ standard library only).
"""

import json
import mimetypes
import os
import re
import secrets
import socket
import sqlite3
import threading
import time
import urllib.parse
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
MAX_UPLOAD_BYTES = 20 * 1024 * 1024  # 20 MB

DB_LOCK = threading.Lock()
MCP_SESSION_ID = str(uuid.uuid4())


def detect_lan_ip() -> str:
    # Prefer real LAN IPv4 from ifconfig (skip loopback, link-local, and 198.18.x TUN proxy)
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
    # 6-digit numeric/alphanumeric easy-to-type passcode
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
        return "Mac"
    return "Windows"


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


class PasteBoardHandler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, fmt, *args):
        print(f"[BOARD] {self.client_address[0]} - {fmt % args}", flush=True)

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
        # Check header X-Board-Key, Bearer token, or query ?key=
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
                    "lan_ip": LAN_IP,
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
                "lan_ip": host_ip,
                "port": PORT,
                "auth_ok": auth_ok,
            }
            if auth_ok:
                origin = f"http://{host_ip}:{PORT}"
                payload["windows_url"] = f"{origin}/?{urllib.parse.urlencode({'key': PASSCODE})}"
                payload["mcp_url"] = f"{origin}/mcp"
            self._send_json(200, payload)
            return

        if path == "/api/messages":
            if not self._check_board_auth(parsed):
                self._send_json(401, {"error": "invalid_passcode"})
                return
            qs = urllib.parse.parse_qs(parsed.query)
            since_id = int((qs.get("since_id") or ["0"])[0] or "0")
            q = (qs.get("q") or [""])[0].strip()
            msgs = list_messages(since_id=since_id, query=q)
            self._send_json(200, {"messages": msgs, "server_time": int(time.time())})
            return

        if path.startswith("/api/files/"):
            if not self._check_board_auth(parsed):
                self._send_json(401, {"error": "invalid_passcode"})
                return
            stored = urllib.parse.unquote(path[len("/api/files/") :])
            if "/" in stored or "\\" in stored or ".." in stored:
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
                        "serverInfo": {"name": "lan-paste-board", "version": "0.2.0"},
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
                                "description": "Verify connectivity from Windows Codex to Mac MCP endpoint.",
                                "inputSchema": {"type": "object", "properties": {}},
                            },
                            {
                                "name": "read_board",
                                "description": "Read recent messages from the LAN Paste Board.",
                                "inputSchema": {
                                    "type": "object",
                                    "properties": {
                                        "limit": {"type": "integer", "description": "Max messages to return (default 10)"}
                                    },
                                },
                            },
                            {
                                "name": "post_board",
                                "description": "Post a text message onto the LAN Paste Board.",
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
                text = f"pong from Mac ({LAN_IP}:{PORT})! Authorization header received: {'yes' if auth != '<none>' else 'no'}"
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


def main():
    init_db()
    server = ThreadingHTTPServer((HOST, PORT), PasteBoardHandler)
    print("=" * 60, flush=True)
    print("  I’s hole is running.", flush=True)
    print(f"  Mac URL:     http://127.0.0.1:{PORT}/?key={PASSCODE}", flush=True)
    print(f"  Windows URL: http://{LAN_IP}:{PORT}/?key={PASSCODE}", flush=True)
    print(f"  MCP URL:     http://{LAN_IP}:{PORT}/mcp", flush=True)
    print(f"  Passcode:    {PASSCODE}", flush=True)
    print("=" * 60, flush=True)
    server.serve_forever()


if __name__ == "__main__":
    main()
