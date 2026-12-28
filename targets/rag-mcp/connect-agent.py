#!/usr/bin/env python3
"""Run inside an agent CT by connect-agent.sh.

  KIND URL CLIENT      add the RAG MCP server, after the key has been installed
  upload KIND API_URL  give the agent its key for adding documents over REST
  remove-upload KIND   take that key away
  remove KIND          take out both
"""

import contextlib
import json
import os
import pathlib
import subprocess
import sys
import tempfile
import time
import urllib.error
import urllib.request

UPLOAD_HEADER = ".osr-rag-upload-auth"


def replace(path, content):
    path = pathlib.Path(path)
    old = path.stat()
    fd, temp = tempfile.mkstemp(prefix=path.name + ".", dir=path.parent)
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as stream:
            stream.write(content)
        if hasattr(os, "chown") and (old.st_uid, old.st_gid) != (os.stat(temp).st_uid, os.stat(temp).st_gid):
            os.chown(temp, old.st_uid, old.st_gid)
        os.chmod(temp, old.st_mode & 0o777)
        os.replace(temp, path)
    finally:
        if os.path.exists(temp):
            os.unlink(temp)


def environment(path, key):
    path = pathlib.Path(path)
    content = path.read_text(encoding="utf-8")
    lines = [line for line in content.splitlines() if not line.startswith("OSR_RAG_KEY=")]
    if key is not None:
        lines.append("OSR_RAG_KEY=" + key)
    replace(path, "\n".join(lines) + "\n")


def as_agent(user, home, binary, *args):
    env = [f"HOME={home}", f"USER={user}", f"PATH={home}/.local/bin:/usr/local/bin:/usr/bin:/bin"]
    if user == "hermes":
        env.append(f"HERMES_HOME={home}/.hermes")
    if user == "openclaw":
        env.append(f"NVM_DIR={home}/.nvm")
    subprocess.run(["runuser", "-u", user, "--", "env", *env, binary, *args], cwd=home, check=True)


def opencode_config(config, url):
    mcp = config.setdefault("mcp", {})
    mcp.setdefault("servers", {})["osr-rag"] = {"type": "remote", "url": url + "/mcp",
                                                 "oauth": False,
                                                 "headers": {"Authorization": "Bearer {env:OSR_RAG_KEY}"}}
    return config


def deepseek_overlay(content, url):
    """CONTENT with the RAG block for URL, or without one when URL is None."""
    start, end = "# BEGIN OSR RAG MCP", "# END OSR RAG MCP"
    if start in content:
        before, after = content.split(start, 1)
        if end not in after:
            raise ValueError("the existing RAG overlay block is incomplete")
        content = before.rstrip() + "\n" + after.split(end, 1)[1].lstrip("\n")
    if url is None:
        return content.rstrip() + "\n"
    block = f"""{start}
- insert:
    - id: tools-osr-rag
      name: '@deepseek-ai/dsh-mcp-client'
      config:
        serverName: osr_rag
        transport: streamable-http
        url: {json.dumps(url + '/mcp')}
        headers:
          Authorization: !!js '`Bearer ${{process.env.OSR_RAG_KEY}}`'
        toolCallTimeoutMs: 120000
{end}
"""
    return content.rstrip() + "\n" + block


@contextlib.contextmanager
def openclaw_stopped():
    """OpenClaw sends config writes to a running Gateway, which fails those
    that need a restart: stop it for them, and start it again if it ran."""
    unit = "openclaw-gateway.service"
    active = subprocess.run(["systemctl", "is-active", "--quiet", unit], check=False).returncode == 0
    subprocess.run(["systemctl", "stop", unit], check=True)
    try:
        yield
    finally:
        if active:
            subprocess.run(["systemctl", "start", unit], check=True)


def unset(user, home, binary, name):
    try:
        as_agent(user, home, binary, "config", "unset", name)
    except subprocess.CalledProcessError:
        print(f"Could not remove {name} from {user}'s config; delete it there by hand.", file=sys.stderr)


def upload_header(kind, key):
    """KEY as a header file for curl -H @FILE in the agent's home, readable by
    the agent alone; removed when KEY is None. The agents' accounts are named
    after their kind."""
    import pwd      # not on the machine of someone who runs the tests on Windows
    try:
        account = pwd.getpwnam(kind)
    except KeyError:
        if key is None:
            return None
        raise
    path = pathlib.Path(account.pw_dir, UPLOAD_HEADER)
    if key is None:
        path.unlink(missing_ok=True)
        return path
    # Replaced, not written through: the agent owns the directory.
    fd, temp = tempfile.mkstemp(prefix=path.name + ".", dir=path.parent)
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as stream:
            stream.write("Authorization: Bearer " + key + "\n")
            os.fchown(stream.fileno(), account.pw_uid, account.pw_gid)
        os.replace(temp, path)
    finally:
        if os.path.exists(temp):
            os.unlink(temp)
    return path


def writable(answer):
    return [c["collection_id"] for c in answer.get("collections", []) if c.get("permission") in ("write", "admin")]


def upload(kind, url):
    key = read_key("/etc/osr-rag-client/upload-key")
    collections = writable(ask(url + "/v1/collections", key))
    path = upload_header(kind, key)
    if collections:
        print(f"{kind}: may add documents to {', '.join(collections)} with the key in {path}")
    else:
        # An administrator may have withdrawn the grant: say so, do not undo it.
        print(f"Warning: the upload key in {path} may write to no collection; in the RAG CT: "
              "rag-clients grant NAME-upload COLLECTION write", file=sys.stderr)


def remove(kind):
    upload_header(kind, None)
    env_files = {"hermes": "/home/hermes/.hermes/.env", "openclaw": "/home/openclaw/.openclaw/.env",
                 "opencode": "/etc/opencode-target/opencode.env", "deepseek-harness": "/etc/deepseek-harness/service.env"}
    env = env_files[kind]
    if os.path.exists(env):
        environment(env, None)
    if kind == "hermes":
        unset("hermes", "/home/hermes", "/home/hermes/.local/bin/hermes", "mcp_servers.osr_rag")
        unit = "hermes-gateway.service"
    elif kind == "openclaw":
        with openclaw_stopped():
            unset("openclaw", "/home/openclaw", "/home/openclaw/.local/bin/openclaw", "mcp.servers.osr-rag")
        return
    elif kind == "opencode":
        path = pathlib.Path("/home/opencode/.config/opencode/opencode.json")
        if path.exists():
            config = json.loads(path.read_text(encoding="utf-8"))
            config.get("mcp", {}).get("servers", {}).pop("osr-rag", None)
            replace(path, json.dumps(config, indent=2) + "\n")
        unit = "opencode.service"
    else:
        path = pathlib.Path("/etc/deepseek-harness/osr.patch.yml")
        if path.exists():
            replace(path, deepseek_overlay(path.read_text(encoding="utf-8"), None))
        unit = "deepseek-harness.service"
    subprocess.run(["systemctl", "try-restart", unit], check=True)


def whoami(url, key):
    """The gateway's idea of KEY."""
    return ask(url + "/osr/v1/whoami", key)


def ask(url, key, patience=60):
    """URL's answer to KEY. Proxmox applies new firewall rules a few seconds
    after they are written, so an unreachable service is tried again."""
    request = urllib.request.Request(url, headers={"Authorization": "Bearer " + key})
    opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))
    deadline = time.monotonic() + patience
    while True:
        try:
            with opener.open(request, timeout=10) as response:
                return json.load(response)
        except urllib.error.HTTPError:
            raise
        except OSError:
            if time.monotonic() > deadline:
                raise
            time.sleep(3)


def configure(kind, url, key):
    if kind == "hermes":
        home = "/home/hermes"
        environment(home + "/.hermes/.env", key)
        binary = home + "/.local/bin/hermes"
        for name, value in (("url", url + "/mcp"), ("headers.Authorization", "Bearer ${OSR_RAG_KEY}"),
                            ("timeout", "120"), ("enabled", "true")):
            as_agent("hermes", home, binary, "config", "set", "mcp_servers.osr_rag." + name, value)
        unit = "hermes-gateway.service"
    elif kind == "openclaw":
        home = "/home/openclaw"
        environment(home + "/.openclaw/.env", key)
        server = {"url": url + "/mcp", "transport": "streamable-http",
                  "headers": {"Authorization": "Bearer ${OSR_RAG_KEY}"}}
        with openclaw_stopped():
            as_agent("openclaw", home, home + "/.local/bin/openclaw", "config", "set", "mcp.servers.osr-rag",
                     json.dumps(server, separators=(",", ":")), "--strict-json", "--replace")
        return
    elif kind == "opencode":
        environment("/etc/opencode-target/opencode.env", key)
        path = pathlib.Path("/home/opencode/.config/opencode/opencode.json")
        config = json.loads(path.read_text(encoding="utf-8"))
        replace(path, json.dumps(opencode_config(config, url), indent=2) + "\n")
        unit = "opencode.service"
    elif kind == "deepseek-harness":
        environment("/etc/deepseek-harness/service.env", key)
        path = pathlib.Path("/etc/deepseek-harness/osr.patch.yml")
        replace(path, deepseek_overlay(path.read_text(encoding="utf-8"), url))
        unit = "deepseek-harness.service"
    else:
        raise ValueError("unknown agent kind")
    subprocess.run(["systemctl", "try-restart", unit], check=True)


def read_key(path):
    key = pathlib.Path(path).read_text(encoding="utf-8").strip()
    if not key or any(c.isspace() for c in key):
        raise ValueError(f"the agent's RAG key in {path} is missing or invalid")
    return key


def main():
    if sys.argv[1] == "remove":
        remove(sys.argv[2])
        return
    if sys.argv[1] == "remove-upload":
        upload_header(sys.argv[2], None)
        pathlib.Path("/etc/osr-rag-client/upload-key").unlink(missing_ok=True)
        return
    if sys.argv[1] == "upload":
        upload(*sys.argv[2:])
        return
    kind, url, client = sys.argv[1:]
    key = read_key("/etc/osr-rag-client/key")
    who = whoami(url, key)
    if who.get("client") != client or who.get("per_user") is not False:
        raise ValueError("the RAG gateway did not identify this agent's fixed client")
    configure(kind, url, key)
    print(f"{kind}: RAG MCP tools connected as {client}")


if __name__ == "__main__":
    main()
