#!/usr/bin/env python3
"""
serve.py —— Aya Studio 的跨域隔离静态服务器（开发/验证用）

为什么需要它：
  Aya.Studio.wasm 是 Emscripten pthreads 构建，必须拿到 SharedArrayBuffer，
  而 SharedArrayBuffer 只在 crossOriginIsolated 的页面里存在。要变成
  crossOriginIsolated，浏览器要求响应头带：
      Cross-Origin-Opener-Policy: same-origin
      Cross-Origin-Embedder-Policy: require-corp
  普通 `python -m http.server` 不会带这两个头，所以页面会卡在加载进度条。
  iOS 端 App 内置的 LocalHTTPServer 用的是同一套头部逻辑。

用法：
  python3 serve.py                     # 服务 ./site 目录，端口 8080
  python3 serve.py --root site --port 9000
  python3 serve.py --tls               # 生成/使用自签证书，走 HTTPS（iPad 需要）
  python3 serve.py --lan               # 打印局域网地址

测完桌面浏览器后，iPad 上最省事的公网 HTTPS 方式是：
  cloudflared tunnel --url http://127.0.0.1:8080
把打印出来的 https://xxx.trycloudflare.com 在 Safari 打开 → 共享 → 添加到主屏幕。
"""

from __future__ import annotations

import argparse
import http.server
import mimetypes
import os
import pathlib
import socket
import socketserver
import ssl
import sys
import urllib.parse

SHIM_PATH = "/__aya/ios-shim.js"
INJECT_TAG = b'<script src="/__aya/ios-shim.js"></script>'

MIME_OVERRIDE = {
    ".wasm": "application/wasm",
    ".data": "application/octet-stream",
    ".js": "text/javascript; charset=utf-8",
    ".mjs": "text/javascript; charset=utf-8",
    ".html": "text/html; charset=utf-8",
    ".json": "application/json; charset=utf-8",
    ".png": "image/png",
    ".svg": "image/svg+xml",
    ".css": "text/css; charset=utf-8",
}

ISOLATION_HEADERS = {
    "Cross-Origin-Opener-Policy": "same-origin",
    "Cross-Origin-Embedder-Policy": "require-corp",
    "Cross-Origin-Resource-Policy": "cross-origin",
    "Access-Control-Allow-Origin": "*",
}


class Handler(http.server.BaseHTTPRequestHandler):
    server_version = "AyaStudioDev/1.0"
    protocol_version = "HTTP/1.1"

    # 由 main() 注入
    root: pathlib.Path = pathlib.Path(".")
    shim: bytes = b""

    def log_message(self, fmt, *args):  # 安静一点，但保留错误
        if str(args[0]).startswith(("4", "5")):
            sys.stderr.write("  %s - %s\n" % (self.address_string(), fmt % args))

    # ---------------- 基础工具 ----------------

    def _resolve(self, raw_path: str) -> tuple[pathlib.Path | None, str]:
        parsed = urllib.parse.urlsplit(raw_path)
        rel = urllib.parse.unquote(parsed.path)
        if rel in ("", "/"):
            rel = "/index.html"
        target = (self.root / rel.lstrip("/")).resolve()
        try:
            target.relative_to(self.root)
        except ValueError:
            return None, "forbidden"
        if target.is_dir():
            target = target / "index.html"
        return target, ""

    def _headers(self, status: int, extra: dict[str, str]) -> None:
        self.send_response(status)
        for key, value in {**ISOLATION_HEADERS, **extra}.items():
            self.send_header(key, value)
        self.end_headers()

    # ---------------- GET / HEAD ----------------

    def do_HEAD(self):
        self._serve(send_body=False)

    def do_GET(self):
        self._serve(send_body=True)

    def do_OPTIONS(self):
        self._headers(204, {"Content-Length": "0"})

    def _serve(self, send_body: bool) -> None:
        path, err = self._resolve(self.path)
        if path is None:
            self._plain(403, b"forbidden", send_body)
            return

        if urllib.parse.urlsplit(self.path).path == SHIM_PATH:
            self._bytes(200, self.shim, "text/javascript; charset=utf-8", send_body)
            return

        if not path.is_file():
            # 原包里没有 welcome.html（开始页 iframe 会去要它），给一个自带首页兜底
            if urllib.parse.urlsplit(self.path).path == "/welcome.html":
                fallback = self.root / "inject" / "welcome.html"
                if fallback.is_file():
                    self._bytes(200, fallback.read_bytes(), "text/html; charset=utf-8", send_body)
                    return
            self._plain(404, b"not found: " + str(path.name).encode(), send_body)
            return

        ctype = MIME_OVERRIDE.get(path.suffix.lower()) or mimetypes.guess_type(str(path))[0] or "application/octet-stream"

        if path.suffix.lower() in (".html", ".htm"):
            data = path.read_bytes()
            if INJECT_TAG not in data:
                lowered = data.lower()
                idx = lowered.find(b"<head")
                if idx >= 0:
                    close = data.find(b">", idx)
                    if close > 0:
                        data = data[: close + 1] + b"\n" + INJECT_TAG + data[close + 1:]
                else:
                    data = INJECT_TAG + data
            self._bytes(200, data, ctype, send_body)
            return

        size = path.stat().st_size
        rng = self.headers.get("Range")
        start, end = 0, size - 1
        partial = False
        if rng and rng.startswith("bytes="):
            raw = rng[6:].split(",")[0].strip()
            try:
                a, _, b = raw.partition("-")
                if a == "" and b:
                    start = max(0, size - int(b))
                else:
                    start = int(a)
                    if b:
                        end = int(b)
                end = min(end, size - 1)
                if start > end:
                    raise ValueError
                partial = True
            except ValueError:
                self._headers(416, {"Content-Range": f"bytes */{size}", "Content-Length": "0"})
                return

        length = end - start + 1
        extra = {
            "Content-Type": ctype,
            "Content-Length": str(length),
            "Accept-Ranges": "bytes",
            "Cache-Control": "no-cache" if path.suffix.lower() in (".html", ".js") else "public, max-age=86400",
        }
        if partial:
            extra["Content-Range"] = f"bytes {start}-{end}/{size}"
        self._headers(206 if partial else 200, extra)
        if not send_body:
            return
        with path.open("rb") as fh:
            fh.seek(start)
            remaining = length
            while remaining > 0:
                chunk = fh.read(min(1 << 20, remaining))
                if not chunk:
                    break
                try:
                    self.wfile.write(chunk)
                except (BrokenPipeError, ConnectionResetError):
                    return
                remaining -= len(chunk)

    def _plain(self, status: int, body: bytes, send_body: bool) -> None:
        self._headers(status, {
            "Content-Type": "text/plain; charset=utf-8",
            "Content-Length": str(len(body)),
        })
        if send_body:
            self.wfile.write(body)

    def _bytes(self, status: int, body: bytes, ctype: str, send_body: bool) -> None:
        self._headers(status, {
            "Content-Type": ctype,
            "Content-Length": str(len(body)),
            "Cache-Control": "no-store",
        })
        if send_body:
            self.wfile.write(body)


class ThreadedServer(socketserver.ThreadingMixIn, http.server.HTTPServer):
    daemon_threads = True
    allow_reuse_address = True


def lan_ips() -> list[str]:
    ips = set()
    try:
        for info in socket.getaddrinfo(socket.gethostname(), None, socket.AF_INET):
            ip = info[4][0]
            if not ip.startswith("127."):
                ips.add(ip)
    except OSError:
        pass
    try:
        s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        s.connect(("8.8.8.8", 80))
        ips.add(s.getsockname()[0])
        s.close()
    except OSError:
        pass
    return sorted(ips)


def ensure_cert(folder: pathlib.Path) -> tuple[pathlib.Path, pathlib.Path]:
    cert = folder / "dev-cert.pem"
    key = folder / "dev-key.pem"
    if cert.exists() and key.exists():
        return cert, key
    os.system(
        "openssl req -x509 -newkey rsa:2048 -nodes -keyout %s -out %s -days 825 "
        "-subj '/CN=aya-studio.local' -addext 'subjectAltName=DNS:localhost,IP:127.0.0.1' >/dev/null 2>&1"
        % (key, cert)
    )
    if not cert.exists():
        raise SystemExit("生成自签证书失败，请先安装 openssl，或改用 cloudflared 隧道。")
    return cert, key


def main() -> None:
    here = pathlib.Path(__file__).resolve().parent
    ap = argparse.ArgumentParser(description="Aya Studio cross-origin-isolated dev server")
    ap.add_argument("--root", default=str(here / "site"), help="网页资源目录（默认 ./site）")
    ap.add_argument("--port", type=int, default=8080)
    ap.add_argument("--bind", default="0.0.0.0")
    ap.add_argument("--tls", action="store_true", help="启用 HTTPS（自签证书）")
    ap.add_argument("--lan", action="store_true", help="打印局域网地址")
    args = ap.parse_args()

    root = pathlib.Path(args.root).resolve()
    if not (root / "index.html").is_file():
        raise SystemExit(
            "在 %s 没找到 index.html。\n先运行：  ./extract.sh /path/to/Roblox-studio-web.zip" % root
        )

    shim_file = here / "inject" / "ios-shim.js"
    Handler.root = root
    Handler.shim = shim_file.read_bytes()

    server = ThreadedServer((args.bind, args.port), Handler)
    scheme = "http"
    if args.tls:
        cert, key = ensure_cert(here)
        ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        ctx.load_cert_chain(str(cert), str(key))
        server.socket = ctx.wrap_socket(server.socket, server_side=True)
        scheme = "https"

    print("Aya Studio dev server")
    print("  root : %s" % root)
    print("  本机 : %s://127.0.0.1:%d/" % (scheme, args.port))
    if args.lan:
        for ip in lan_ips():
            print("  局域网: %s://%s:%d/" % (scheme, ip, args.port))
    if scheme == "http":
        print("  提示 : 局域网 http 不是安全上下文，SharedArrayBuffer 会被禁用；")
        print("         iPad 真机请用 --tls + 信任自签证书，或 cloudflared 隧道拿 HTTPS 域名。")
    print("  COOP/COEP 已开启，页面应显示 crossOriginIsolated = true")
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        print("\nbye")


if __name__ == "__main__":
    main()
