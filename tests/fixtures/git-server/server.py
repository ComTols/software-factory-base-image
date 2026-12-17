#!/usr/bin/python3
"""Minimal HTTPS smart-Git test server (tests only).

Serves bare repositories below --root through `git http-backend` and
enforces HTTP Basic authentication per repository, configured in a JSON file:

  {"repos": {"team/backend.git": {"username": "oauth2", "token": "tok-1", "public": false}}}

Public repositories allow anonymous fetches; pushes always require the
repository's own credentials. Every request is appended as one JSON line to
--log, including the credentials presented (synthetic test tokens only), so
tests can verify which credential was sent to which repository.
"""

import argparse
import base64
import json
import os
import ssl
import subprocess
import sys
import threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import urlsplit

LOCK = threading.Lock()


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.0"
    server_version = "factory-test-git/1"

    def log_message(self, fmt, *args):  # silence default logging
        pass

    def _log(self, entry):
        with LOCK, open(self.server.log_path, "a", encoding="utf-8") as handle:
            handle.write(json.dumps(entry) + "\n")

    def _deny(self, repo_key, reason):
        self._log({"repo": repo_key, "path": self.path, "result": "denied", "reason": reason,
                   "presented": self._presented()})
        self.send_response(401)
        self.send_header("WWW-Authenticate", 'Basic realm="factory-test"')
        self.send_header("Content-Length", "0")
        self.end_headers()

    def _presented(self):
        header = self.headers.get("Authorization", "")
        if not header.startswith("Basic "):
            return None
        try:
            user, _, token = base64.b64decode(header[6:]).decode().partition(":")
        except Exception:  # noqa: BLE001
            return {"malformed": True}
        return {"username": user, "token": token}

    def _route(self):
        with open(self.server.config_path, encoding="utf-8") as handle:
            self.server.repos = json.load(handle)["repos"]
        parts = urlsplit(self.path)
        path = parts.path.lstrip("/")
        for key in sorted(self.server.repos, key=len, reverse=True):
            if path == key or path.startswith(key + "/"):
                return key, "/" + path, parts.query
        return None, "/" + path, parts.query

    def _body(self):
        if self.headers.get("Transfer-Encoding", "").lower() == "chunked":
            chunks = []
            while True:
                size = int(self.rfile.readline().strip().split(b";")[0], 16)
                if size == 0:
                    self.rfile.readline()
                    break
                chunks.append(self.rfile.read(size))
                self.rfile.readline()
            return b"".join(chunks)
        length = int(self.headers.get("Content-Length", "0") or 0)
        return self.rfile.read(length) if length else b""

    def _handle(self):
        repo_key, path_info, query = self._route()
        if repo_key is None:
            self.send_response(404)
            self.send_header("Content-Length", "0")
            self.end_headers()
            return
        repo = self.server.repos[repo_key]
        is_push = "git-receive-pack" in path_info or "service=git-receive-pack" in query
        presented = self._presented()
        authenticated = bool(presented) and presented.get("username") == repo["username"] and presented.get("token") == repo["token"]
        if presented and not authenticated:
            self._deny(repo_key, "invalid credentials")
            return
        if not authenticated and (is_push or not repo.get("public", False)):
            self._deny(repo_key, "credentials required")
            return
        body = self._body() if self.command == "POST" else b""
        env = {
            "PATH": "/usr/bin:/bin",
            "GIT_PROJECT_ROOT": self.server.root,
            "GIT_HTTP_EXPORT_ALL": "1",
            "PATH_INFO": path_info,
            "QUERY_STRING": query,
            "REQUEST_METHOD": self.command,
            "CONTENT_TYPE": self.headers.get("Content-Type", ""),
            "CONTENT_LENGTH": str(len(body)),
            "REMOTE_USER": presented["username"] if authenticated else "",
            "REMOTE_ADDR": self.client_address[0],
            "GIT_HTTP_MAX_REQUEST_BUFFER": "100M",
            "HOME": "/tmp",
        }
        if self.headers.get("Content-Encoding"):
            env["HTTP_CONTENT_ENCODING"] = self.headers["Content-Encoding"]
        if self.headers.get("Git-Protocol"):
            env["GIT_PROTOCOL"] = self.headers["Git-Protocol"]
        self._log({"repo": repo_key, "path": self.path, "result": "ok", "push": is_push,
                   "authenticated": authenticated, "presented": presented})
        proc = subprocess.run(["git", "http-backend"], input=body, env=env, capture_output=True, check=False)
        output = proc.stdout
        header_blob, _, payload = output.partition(b"\r\n\r\n")
        if not _:
            header_blob, _, payload = output.partition(b"\n\n")
        status = 200
        headers = []
        for line in header_blob.decode("latin-1").splitlines():
            name, _, value = line.partition(":")
            if name.lower() == "status":
                status = int(value.strip().split()[0])
            elif name:
                headers.append((name.strip(), value.strip()))
        self.send_response(status)
        for name, value in headers:
            self.send_header(name, value)
        self.send_header("Content-Length", str(len(payload)))
        self.end_headers()
        self.wfile.write(payload)
        if proc.stderr:
            sys.stderr.write(proc.stderr.decode(errors="replace"))

    do_GET = _handle
    do_POST = _handle


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--root", required=True)
    parser.add_argument("--config", required=True)
    parser.add_argument("--cert", required=True)
    parser.add_argument("--key", required=True)
    parser.add_argument("--log", required=True)
    parser.add_argument("--port", type=int, default=8443)
    parser.add_argument("--http-port", type=int, default=0,
                        help="additional plain-HTTP listener with the same repositories (allowInsecureHttp tests)")
    args = parser.parse_args()

    repos = {}

    def make_server(port):
        server = ThreadingHTTPServer(("0.0.0.0", port), Handler)
        server.root = args.root
        server.log_path = args.log
        server.config_path = args.config
        server.repos = repos
        return server

    server = make_server(args.port)
    context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    context.load_cert_chain(args.cert, args.key)
    server.socket = context.wrap_socket(server.socket, server_side=True)
    if args.http_port:
        plain = make_server(args.http_port)
        threading.Thread(target=plain.serve_forever, daemon=True).start()
    print(f"git test server listening on {args.port}", flush=True)
    server.serve_forever()


if __name__ == "__main__":
    main()
