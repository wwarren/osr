"""Read-only connectors: what a source holds now, one Item per document.

Nothing from a source is executed: Git repositories are fetched bare, without
a checkout, and read as objects.
"""

import base64
import fnmatch
import json
import os
import re
import stat
import subprocess
from dataclasses import dataclass, field
from urllib.parse import quote, urlsplit

from . import dates, urlfetch
from .errors import Permanent, Transient
from .extract import HTML, mime_of

NAME_RE = re.compile(r"[a-z0-9][a-z0-9._-]{0,62}")
BRANCH_RE = re.compile(r"[A-Za-z0-9][A-Za-z0-9._/-]{0,199}")
GIT_PROTOCOLS = "https:http"


@dataclass
class Item:
    source: str
    source_uri: str
    name: str                       # chooses the reader and the default title
    path: str | None
    read: object = field(repr=False)  # () -> bytes
    size: int = 0
    mime: str | None = None
    # (stamp, kind) candidates that rank above and below the document's own.
    created: tuple = (None, None)
    modified: tuple = (None, None)
    fallback_modified: tuple = (None, None)
    facts: dict = field(default_factory=dict)


def included(path, globs):
    return not globs or any(fnmatch.fnmatchcase(path, g) for g in globs)


def check_source(kind, uri, branch, settings):
    """The canonical (uri, branch) of a connection, or ValueError."""
    if kind in ("git", "gitea"):
        try:
            parts = urlsplit(uri)
            _ = parts.port
        except ValueError:
            raise ValueError("uri is malformed") from None
        if parts.scheme not in GIT_PROTOCOLS.split(":") or (not parts.hostname and parts.scheme != "file"):
            raise ValueError("uri must be an http(s) clone URL")
        if parts.username is not None or parts.password is not None:
            raise ValueError("uri may not carry credentials; use credential")
        if parts.query or parts.fragment or re.search(r"[\x00-\x20\x7f]", uri):
            raise ValueError("uri must be a plain clone URL")
        branch = branch or "main"
        if not BRANCH_RE.fullmatch(branch) or ".." in branch or "//" in branch or branch.endswith(("/", ".lock", ".")):
            raise ValueError("branch is not a valid branch name")
        return uri, branch
    if branch:
        raise ValueError("only git sources have a branch")
    if kind == "filesystem":
        path = uri.strip("/") or "."
        if any(part == ".." for part in path.split("/")) or "\0" in path:
            raise ValueError("uri must be a directory below the import root")
        return path, None
    if kind == "url":
        try:
            urlfetch.check_url(uri, settings.url_allowlist)
        except Permanent as exc:
            raise ValueError(str(exc)) from None
        return uri.split("#", 1)[0], None
    raise ValueError("kind must be gitea, git, filesystem or url")


class Git:
    def __init__(self, source, settings):
        self.source, self.settings = source, settings
        self.directory = os.path.join(settings.state_dir, "git", source["source_id"] + ".git")
        self.env = {
            "PATH": os.environ.get("PATH", "/usr/bin:/bin"), "HOME": "/nonexistent", "LC_ALL": "C.UTF-8",
            "GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": "/dev/null", "GIT_TERMINAL_PROMPT": "0",
            "GIT_ALLOW_PROTOCOL": GIT_PROTOCOLS, "GIT_NO_REPLACE_OBJECTS": "1",
        }
        config = [("core.hooksPath", "/dev/null"), ("http.followRedirects", "false"),
                  ("gc.autoDetach", "false"), ("maintenance.autoDetach", "false")]
        if source["credential"]:
            config.append(("http.extraHeader", self._credential()))
        # Through the environment: a process list shows arguments.
        self.env["GIT_CONFIG_COUNT"] = str(len(config))
        for i, (key, value) in enumerate(config):
            self.env[f"GIT_CONFIG_KEY_{i}"], self.env[f"GIT_CONFIG_VALUE_{i}"] = key, value

    def _credential(self):
        name = self.source["credential"]
        try:
            with open(os.path.join(self.settings.credentials_dir, name), encoding="utf-8") as f:
                entry = json.load(f)
            origin, user, token = entry["origin"], entry.get("username") or "osr-rag", entry["token"]
        except (OSError, ValueError, KeyError, TypeError) as exc:
            raise Permanent(f"credential {name} is missing or unreadable") from exc
        parts = urlsplit(self.source["uri"])
        # A credential goes to the server it was made for and to no other.
        if origin.rstrip("/") != f"{parts.scheme}://{parts.netloc}":
            raise Permanent(f"credential {name} is for another server")
        return "Authorization: Basic " + base64.b64encode(f"{user}:{token}".encode()).decode()

    def git(self, *args, **kwargs):
        try:
            return subprocess.run(["git", "--git-dir", self.directory, *args], env=self.env, check=True,
                                  stdin=subprocess.DEVNULL, capture_output=True,
                                  timeout=self.settings.git_timeout, **kwargs).stdout
        except subprocess.TimeoutExpired as exc:
            raise Transient(f"git {args[0]} took too long") from exc
        except subprocess.CalledProcessError as exc:
            if args[0] != "fetch":
                raise Permanent(f"git {args[0]} failed") from exc
            text = exc.stderr.decode("utf-8", "replace")
            if "couldn't find remote ref" in text:
                raise Permanent(f"the repository has no branch {self.source['branch']}") from exc
            if re.search(r"Authentication failed|could not read Username|not found|40[13]", text):
                raise Permanent("the server refused the repository: check the URL and credential") from exc
            raise Transient("git fetch failed") from exc

    def history(self, commit):
        """path -> (first commit time or None, last commit time)."""
        shallow = self.git("rev-parse", "--is-shallow-repository").strip() == b"true"
        raw = self.git("log", "--reverse", "--topo-order", "--no-show-signature", "--format=%x01%ct", "--name-status", "-z", "-M",
                       "--end-of-options", commit).decode("utf-8", "surrogateescape")
        first, last = {}, {}
        for record in raw.split("\x01")[1:]:
            head, _, rest = record.partition("\0")
            stamp = int(head.strip())
            fields = [f for f in rest.lstrip("\n").split("\0")]
            i = 0
            while i < len(fields):
                status = fields[i].strip("\n")
                if not status:
                    i += 1
                    continue
                if status[0] in "RC":
                    old, new = fields[i + 1], fields[i + 2]
                    i += 3
                    # A traced rename keeps its history; a copy is a new file.
                    first[new] = first.get(old) if status[0] == "R" else stamp
                else:
                    new = fields[i + 1]
                    i += 2
                    if status[0] == "A":
                        first.setdefault(new, stamp)
                last[new] = max(stamp, last.get(new, 0))
        return {path: (None if shallow else first.get(path), last[path]) for path in last}

    def items(self):
        source = self.source
        os.makedirs(os.path.dirname(self.directory), mode=0o700, exist_ok=True)
        if not os.path.isdir(self.directory):
            subprocess.run(["git", "init", "-q", "--bare", self.directory], env=self.env, check=True, capture_output=True)
        ref = "refs/heads/" + source["branch"]
        # A server's repository may itself be shallow; history() then says so.
        self.git("fetch", "-q", "--no-tags", "--force", "--update-shallow", "--end-of-options", source["uri"], f"+{ref}:refs/osr/head")
        commit = self.git("rev-parse", "--verify", "refs/osr/head^{commit}").decode().strip()
        history = self.history(commit)
        for entry in self.git("ls-tree", "-r", "-z", "-l", commit).split(b"\0"):
            if not entry:
                continue
            head, _, name = entry.partition(b"\t")
            mode, kind, blob, size = head.split()
            if kind != b"blob" or mode == b"120000":      # submodules and symlinks
                continue
            path = name.decode("utf-8", "surrogateescape")
            if not path.isprintable() or not included(path, source["include_globs"]):
                continue
            created, modified = history.get(path, (None, None))
            blob = blob.decode()
            yield Item(
                source["kind"], f"{source['kind']}://{source['name']}/{quote(path)}", path, path,
                lambda blob=blob: self.git("cat-file", "blob", blob), int(size), mime_of(path),
                (created, dates.GIT), (modified, dates.GIT),
                facts={"repository": source["name"], "branch": source["branch"], "commit": commit})


class Filesystem:
    """A directory below the import root, opened without following any link."""

    def __init__(self, source, settings):
        self.source, self.settings = source, settings

    def _read(self, path, limit):
        flags = os.O_RDONLY | os.O_NOFOLLOW | os.O_CLOEXEC
        handle = os.open(self.settings.import_root, flags | os.O_DIRECTORY)
        try:
            parts = [p for p in path.split("/") if p not in ("", ".")]
            for i, part in enumerate(parts):
                extra = os.O_DIRECTORY if i < len(parts) - 1 else os.O_NONBLOCK
                inner = os.open(part, flags | extra, dir_fd=handle)
                os.close(handle)
                handle = inner
            if not stat.S_ISREG(os.fstat(handle).st_mode):
                raise Permanent("not a regular file")
            with os.fdopen(handle, "rb") as f:
                handle = None
                return f.read(limit + 1)
        except OSError as exc:
            raise Permanent(f"the file cannot be read ({type(exc).__name__})") from exc
        finally:
            if handle is not None:
                os.close(handle)

    def items(self):
        root = os.path.realpath(self.settings.import_root)
        top = os.path.join(root, self.source["uri"])
        if os.path.realpath(top) != os.path.normpath(top) or not os.path.isdir(top):
            # Not "empty": that would drop every document of an unmounted folder.
            raise Permanent("the import directory does not exist")

        def failed(error):
            raise Transient(f"the import directory cannot be listed ({type(error).__name__})")

        for here, folders, files in os.walk(top, onerror=failed):
            folders[:] = sorted(f for f in folders if not f.startswith("."))
            for name in sorted(files):
                full = os.path.join(here, name)
                path = os.path.relpath(full, top)
                try:
                    info = os.lstat(full)
                except FileNotFoundError:
                    continue
                if name.startswith(".") or not stat.S_ISREG(info.st_mode) or not path.isprintable() \
                        or not included(path, self.source["include_globs"]):
                    continue
                inner = os.path.relpath(full, root)
                yield Item("filesystem", f"file://{self.source['name']}/{quote(path)}", path, path,
                           lambda inner=inner: self._read(inner, self.settings.max_document), info.st_size, mime_of(path),
                           fallback_modified=(int(info.st_mtime), dates.MTIME))


class Url:
    def __init__(self, source, settings):
        self.source, self.settings = source, settings

    def items(self):
        page = urlfetch.fetch(self.source["uri"], self.settings.url_allowlist, self.settings.max_document)
        path = urlsplit(self.source["uri"]).path
        kinds = {"application/xhtml+xml": HTML, "application/octet-stream": None, "": None}
        mime = kinds.get(page.content_type, page.content_type) or mime_of(path) or HTML
        facts = {"final_url": page.url} if page.url != self.source["uri"] else {}
        yield Item("url", self.source["uri"], path.rsplit("/", 1)[-1] or self.source["name"], None,
                   lambda: page.data, len(page.data), mime,
                   fallback_modified=(dates.parse(page.last_modified), dates.HTTP), facts=facts)


def connect(source, settings):
    return {"git": Git, "gitea": Git, "filesystem": Filesystem, "url": Url}[source["kind"]](source, settings)
