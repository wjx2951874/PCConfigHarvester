#!/usr/bin/env python3
"""
schoolwjs 采集包接收端 —— 零依赖，只用标准库

启动：
    export HARVEST_TOKEN="你设定的口令"
    export HARVEST_DIR="./data"
    python3 receiver.py 8080

接口：
    GET  /health      探活，采集器据此判断后端可用
    POST /api/upload  接收单个文件，JSON 体含 base64 内容与 sha256

设计要点：
    - 每个文件独立提交，采集端被中途打断不会造成半截文件
    - 收到后重算 sha256 与声明值比对，不一致直接拒收
    - 路径做了穿越防护，上传端无法写到 HARVEST_DIR 之外
"""

import base64
import hashlib
import json
import os
import sys
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

TOKEN = os.environ.get("HARVEST_TOKEN", "")
DATA_DIR = Path(os.environ.get("HARVEST_DIR", "./data")).resolve()
MAX_BODY = 64 * 1024 * 1024  # 单文件上限 64MB（base64 后）


class Handler(BaseHTTPRequestHandler):
    server_version = "schoolwjs-receiver/1.0"

    def log_message(self, fmt, *args):
        sys.stderr.write("[%s] %s\n" % (time.strftime("%Y-%m-%d %H:%M:%S"), fmt % args))

    def _send(self, code, obj):
        body = json.dumps(obj, ensure_ascii=False).encode("utf-8")
        self.send_response(code)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def _authorized(self):
        if not TOKEN:
            return True
        return self.headers.get("Authorization", "") == "Bearer " + TOKEN

    def do_GET(self):
        if self.path.rstrip("/") in ("", "/health"):
            self._send(200, {"ok": True, "service": "schoolwjs-receiver", "time": time.time()})
        else:
            self._send(404, {"error": "not found"})

    def do_POST(self):
        if self.path.rstrip("/") != "/api/upload":
            self._send(404, {"error": "not found"})
            return

        if not self._authorized():
            self._send(401, {"error": "unauthorized"})
            return

        try:
            length = int(self.headers.get("Content-Length", "0"))
        except ValueError:
            self._send(400, {"error": "bad content-length"})
            return

        if length <= 0 or length > MAX_BODY:
            self._send(413, {"error": "body size out of range", "limit": MAX_BODY})
            return

        raw = self.rfile.read(length)
        try:
            payload = json.loads(raw.decode("utf-8"))
        except Exception as exc:
            self._send(400, {"error": "bad json: %s" % exc})
            return

        machine = str(payload.get("machine") or "unknown")
        for ch in ("/", "\\", ":", ".."):
            machine = machine.replace(ch, "_")

        rel = str(payload.get("path") or "").replace("\\", "/").lstrip("/")
        parts = [p for p in rel.split("/") if p and p != "."]
        if not parts or ".." in parts:
            self._send(400, {"error": "invalid path"})
            return

        try:
            blob = base64.b64decode(payload.get("content") or "", validate=True)
        except Exception as exc:
            self._send(400, {"error": "bad base64: %s" % exc})
            return

        actual = hashlib.sha256(blob).hexdigest()
        declared = (payload.get("sha256") or "").lower()
        if declared and declared != actual:
            self._send(400, {"error": "sha256 mismatch", "declared": declared, "actual": actual})
            return

        dest = (DATA_DIR / machine / Path(*parts)).resolve()
        if not str(dest).startswith(str(DATA_DIR) + os.sep):
            self._send(400, {"error": "path escapes data dir"})
            return

        dest.parent.mkdir(parents=True, exist_ok=True)
        tmp = dest.with_suffix(dest.suffix + ".part")
        tmp.write_bytes(blob)
        os.replace(tmp, dest)          # 原子写入，避免半截文件

        self.log_message("saved %s (%d bytes)", dest, len(blob))
        self._send(200, {"ok": True, "sha256": actual, "size": len(blob), "saved": str(dest)})


def main():
    port = int(sys.argv[1]) if len(sys.argv) > 1 else 8080
    DATA_DIR.mkdir(parents=True, exist_ok=True)
    if not TOKEN:
        sys.stderr.write("警告：未设置 HARVEST_TOKEN，接口处于无认证状态。\n")
    sys.stderr.write("监听 0.0.0.0:%d，数据目录 %s\n" % (port, DATA_DIR))
    ThreadingHTTPServer(("0.0.0.0", port), Handler).serve_forever()


if __name__ == "__main__":
    main()