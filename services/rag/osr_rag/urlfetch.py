"""Fetch a public http(s) URL without becoming a way into the private network.

Every hop is checked: scheme, port, host allowlist, and each address the name
resolves to. The connection then goes to the address that was checked, so a
name that resolves differently a moment later (DNS rebinding) changes nothing.
"""

import http.client
import ipaddress
import socket
import ssl
import time
from dataclasses import dataclass
from urllib.parse import urljoin, urlsplit

from .errors import Permanent, Transient

MAX_REDIRECTS = 5
# Global by IANA's registry, but they carry an IPv4 address that may not be.
_TUNNELS = [ipaddress.ip_network(n) for n in ("64:ff9b::/96", "64:ff9b:1::/48", "2002::/16", "2001::/32")]


@dataclass
class Fetched:
    url: str
    data: bytes
    content_type: str
    last_modified: str | None


def public_address(text):
    address = ipaddress.ip_address(text.split("%", 1)[0])
    if address.version == 6 and address.ipv4_mapped:
        address = address.ipv4_mapped
    if address.version == 6 and any(address in network for network in _TUNNELS):
        return False
    return address.is_global and not address.is_multicast


def resolve(host, port):
    try:
        found = socket.getaddrinfo(host, port, type=socket.SOCK_STREAM)
    except OSError as exc:
        raise Transient(f"cannot resolve {host}") from exc
    return [item[4][0] for item in found]


def check_url(url, allowlist=()):
    """(scheme, host, port, target) of an acceptable URL, or Permanent."""
    try:
        parts = urlsplit(url)
        port = parts.port
    except ValueError as exc:
        raise Permanent("the URL is malformed") from exc
    host = (parts.hostname or "").rstrip(".").lower()
    if parts.scheme not in ("http", "https") or not host:
        raise Permanent("only http and https URLs can be imported")
    if parts.username is not None or parts.password is not None:
        raise Permanent("a URL may not carry credentials")
    if any(ord(c) <= 32 or ord(c) == 127 for c in url):
        raise Permanent("the URL is malformed")
    default = 443 if parts.scheme == "https" else 80
    if (port or default) != default:
        raise Permanent("only ports 80 and 443 can be imported")
    if allowlist and not any(host == h or (h.startswith(".") and host.endswith(h)) for h in allowlist):
        raise Permanent(f"{host} is not in RAG_URL_ALLOWLIST")
    target = (parts.path or "/") + (f"?{parts.query}" if parts.query else "")
    return parts.scheme, host, default, target


def _connect(scheme, host, port, timeout):
    addresses = resolve(host, port)
    # One private answer among public ones is an attack or a mistake.
    if not addresses or not all(public_address(a) for a in addresses):
        raise Permanent(f"{host} is not a public address")
    sock = socket.create_connection((addresses[0], port), timeout=timeout)
    if scheme == "https":
        try:
            sock = ssl.create_default_context().wrap_socket(sock, server_hostname=host)
        except BaseException:
            sock.close()
            raise
    connection = http.client.HTTPConnection(host, port, timeout=timeout)
    connection.sock = sock
    return connection


def fetch(url, allowlist=(), limit=50 * 1024 * 1024, timeout=60, connect=_connect):
    deadline = time.monotonic() + timeout
    for _ in range(MAX_REDIRECTS + 1):
        scheme, host, port, target = check_url(url, allowlist)
        connection = None
        try:
            connection = connect(scheme, host, port, min(20, timeout))
            connection.request("GET", target, headers={
                "Host": host, "User-Agent": "osr-rag/1.0", "Accept-Encoding": "identity", "Connection": "close"})
            response = connection.getresponse()
            if response.status in (301, 302, 303, 307, 308):
                location = response.getheader("Location")
                if not location:
                    raise Permanent("the server redirected to nowhere")
                url = urljoin(url, location).split("#", 1)[0]
                continue
            if response.status != 200:
                error = Transient if response.status == 429 or response.status >= 500 else Permanent
                raise error(f"the server answered HTTP {response.status}")
            parts, size = [], 0
            while chunk := response.read1(65536):
                size += len(chunk)
                if size > limit:
                    raise Permanent("the page is larger than the document limit")
                if time.monotonic() > deadline:
                    raise Transient("the download took too long")
                parts.append(chunk)
            return Fetched(url, b"".join(parts), (response.getheader("Content-Type") or "").split(";")[0].strip().lower(),
                           response.getheader("Last-Modified"))
        except (OSError, http.client.HTTPException) as exc:
            raise Transient(f"{host} could not be read ({type(exc).__name__})") from exc
        finally:
            if connection is not None:
                connection.close()
    raise Permanent("too many redirects")
