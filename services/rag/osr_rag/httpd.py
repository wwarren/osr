"""The HTTP server the API, MCP server and gateway share (standard library)."""

import http.server
import json
import logging
import re
import secrets
import socket
import threading
import time

import psycopg
import psycopg_pool

from .errors import RagError, bad_request, trace

log = logging.getLogger("osr-rag.http")


class Handler(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    server_version = "osr-rag"
    sys_version = ""
    timeout = 60

    def version_string(self):
        return self.server_version

    def log_message(self, fmt, *args):      # access lines are written by handle_any
        log.debug(fmt, *args)

    def body(self, limit):
        """The request body, refused before it is read when it is too large."""
        if self.headers.get("transfer-encoding"):
            raise RagError(411, "length_required", "Send a Content-Length")
        lengths = self.headers.get_all("content-length") or ["0"]
        if len(lengths) != 1 or not re.fullmatch(r"[0-9]{1,12}", lengths[0].strip()):
            raise bad_request("Invalid Content-Length")
        size = int(lengths[0])
        if size > limit:
            raise RagError(413, "too_large", "The request is over the size limit")
        data = self.rfile.read(size)
        if len(data) != size:
            raise bad_request("The body ended early")
        self.unread = False
        return data

    def json_body(self, limit):
        try:
            return json.loads(self.body(limit) or b"{}")
        except (ValueError, RecursionError):
            raise bad_request("The body is not valid JSON") from None

    def reply(self, status, body=None, headers=(), content_type="application/json"):
        data = b"" if body is None else body if isinstance(body, bytes) else \
            json.dumps(body, ensure_ascii=False, separators=(",", ":")).encode()
        self.status = status
        self.send_response(status)
        if data:
            self.send_header("Content-Type", content_type)
        self.send_header("Content-Length", str(len(data)))
        self.send_header("X-Request-Id", self.request_id)
        self.send_header("Cache-Control", "no-store")
        self.send_header("X-Content-Type-Options", "nosniff")
        for name, value in headers:
            self.send_header(name, value)
        if self.unread:
            # An unread body would be taken for the next request.
            self.send_header("Connection", "close")
            self.close_connection = True
        self.end_headers()
        if self.command != "HEAD":
            self.wfile.write(data)

    def error(self, exc):
        headers = [("WWW-Authenticate", "Bearer")] if exc.status == 401 else []
        self.reply(exc.status, {"error": {"code": exc.code, "message": exc.message, "request_id": self.request_id}}, headers)

    def respond(self):
        raise NotImplementedError

    def handle_any(self):
        started = time.monotonic()
        self.request_id, self.who, self.status, self.route = "req_" + secrets.token_hex(8), "-", 0, "-"
        self.unread = bool(self.headers.get("transfer-encoding")) or self.headers.get("content-length", "0").strip() != "0"
        if not self.server.slots.acquire(timeout=10):
            self.error(RagError(503, "busy", "The server is busy; try again"))
            return
        try:
            try:
                self.respond()
            except RagError as exc:
                self.error(exc)
            except (psycopg.OperationalError, psycopg_pool.PoolTimeout) as exc:
                log.error("request=%s database: %s", self.request_id, type(exc).__name__)
                self.error(RagError(503, "unavailable", "The database is unavailable"))
            except (BrokenPipeError, ConnectionResetError, TimeoutError):
                self.close_connection = True
            except Exception as exc:
                log.error("request=%s failed\n%s", self.request_id, trace(exc))
                if not self.status:
                    self.error(RagError(500, "internal", "Internal error"))
                self.close_connection = True
        except OSError:                         # the client went away before its answer
            self.close_connection = True
        finally:
            self.server.slots.release()
            elapsed = time.monotonic() - started
            self.server.count(self.route, self.status, elapsed)
            # The route's pattern: a path or query may name a document.
            log.info("request=%s principal=%s method=%s route=%s status=%d ms=%d",
                     self.request_id, self.who, self.command, self.route, self.status, elapsed * 1000)

    do_GET = do_POST = do_PATCH = do_DELETE = do_HEAD = do_PUT = do_OPTIONS = handle_any


class Server(http.server.ThreadingHTTPServer):
    daemon_threads = True
    allow_reuse_address = True
    request_queue_size = 64

    def __init__(self, address, handler, slots):
        if ":" in address[0]:
            self.address_family = socket.AF_INET6
        self.slots = threading.BoundedSemaphore(slots)
        self.requests, self.seconds, self.metrics_lock = {}, {}, threading.Lock()
        super().__init__(address, handler)

    def count(self, route, status, elapsed):
        with self.metrics_lock:
            key = (route, status)
            self.requests[key] = self.requests.get(key, 0) + 1
            total, number = self.seconds.get(route, (0.0, 0))
            self.seconds[route] = (total + elapsed, number + 1)

    def handle_error(self, request, client_address):
        log.debug("connection error", exc_info=True)
