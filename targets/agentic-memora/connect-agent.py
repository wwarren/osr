#!/usr/bin/env python3
"""Run inside an agent CT by connect-agent.sh.

  KIND URL CLIENT   add the Agentic Memora MCP server, after the key has been installed
  remove KIND       take it out again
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
    lines = [line for line in content.splitlines() if not line.startswith("OSR_AGENTIC_MEMORA_KEY=")]
    if key is not None:
        lines.append("OSR_AGENTIC_MEMORA_KEY=" + key)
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
    mcp.setdefault("servers", {})["osr-agentic-memora"] = {"type": "remote", "url": url + "/mcp",
                                                 "oauth": False,
                                                 "headers": {"Authorization": "Bearer {env:OSR_AGENTIC_MEMORA_KEY}"}}
    return config


def pithagoras_config(config, url):
    """pi's mcp.json; pi reads the key from the portal's environment."""
    config.setdefault("mcpServers", {})["osr-agentic-memora"] = {"url": url + "/mcp", "timeout": 120,
                                                 "headers": {"Authorization": "Bearer ${OSR_AGENTIC_MEMORA_KEY}"}}
    return config


VIBE_SERVER = pathlib.Path("/home/vibe/.vibe/config.d/osr-agentic-memora.toml")


def vibe_server(url):
    """Vibe's entry for the Agentic Memora MCP server at URL, a file of its own in config.d;
    Vibe reads the key from ~/.vibe/.env. None removes it."""
    if url is None:
        VIBE_SERVER.unlink(missing_ok=True)
    else:
        content = f"""# Written by Open Smart Router (targets/agentic-memora/connect-agent.sh).
[[mcp_servers]]
name = "osr-agentic-memora"
transport = "streamable-http"
url = {json.dumps(url + "/mcp")}
tool_timeout_sec = 120
auth = {{ type = "static", api_key_env = "OSR_AGENTIC_MEMORA_KEY" }}
"""
        # The agent owns this directory: a new file, never one written through a link.
        owner = VIBE_SERVER.parent.stat()
        fd, temp = tempfile.mkstemp(prefix="osr-", dir=VIBE_SERVER.parent)
        try:
            with os.fdopen(fd, "w", encoding="utf-8") as stream:
                stream.write(content)
                if hasattr(os, "fchown"):
                    os.fchown(stream.fileno(), owner.st_uid, owner.st_gid)
            os.replace(temp, VIBE_SERVER)
        finally:
            if os.path.exists(temp):
                os.unlink(temp)
    # Its chat endpoint starts Vibe again, with the new configuration, when needed.
    subprocess.run(["systemctl", "stop", "vibe-acp@*.service"], check=True)


def deepseek_overlay(content, url):
    """CONTENT with the Agentic Memora block for URL, or without one when URL is None."""
    start, end = "# BEGIN OSR AGENTIC MEMORA MCP", "# END OSR AGENTIC MEMORA MCP"
    if start in content:
        before, after = content.split(start, 1)
        if end not in after:
            raise ValueError("the existing Agentic Memora overlay block is incomplete")
        content = before.rstrip() + "\n" + after.split(end, 1)[1].lstrip("\n")
    if url is None:
        return content.rstrip() + "\n"
    block = f"""{start}
- insert:
    - id: tools-osr-agentic-memora
      name: '@deepseek-ai/dsh-mcp-client'
      config:
        serverName: osr_agentic_memora
        transport: streamable-http
        url: {json.dumps(url + '/mcp')}
        headers:
          Authorization: !!js '`Bearer ${{process.env.OSR_AGENTIC_MEMORA_KEY}}`'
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


def remove(kind):
    env_files = {"hermes": "/home/hermes/.hermes/.env", "openclaw": "/home/openclaw/.openclaw/.env",
                 "opencode": "/etc/opencode-target/opencode.env", "deepseek-harness": "/etc/deepseek-harness/service.env",
                 "pithagoras": "/etc/pithagoras-target/pithagoras.env", "vibe": "/home/vibe/.vibe/.env"}
    env = env_files[kind]
    if os.path.exists(env):
        environment(env, None)
    if kind == "hermes":
        unset("hermes", "/home/hermes", "/home/hermes/.local/bin/hermes", "mcp_servers.osr_agentic_memora")
        unit = "hermes-gateway.service"
    elif kind == "openclaw":
        with openclaw_stopped():
            unset("openclaw", "/home/openclaw", "/home/openclaw/.local/bin/openclaw", "mcp.servers.osr-agentic-memora")
        return
    elif kind == "opencode":
        path = pathlib.Path("/home/opencode/.config/opencode/opencode.json")
        if path.exists():
            config = json.loads(path.read_text(encoding="utf-8"))
            config.get("mcp", {}).get("servers", {}).pop("osr-agentic-memora", None)
            replace(path, json.dumps(config, indent=2) + "\n")
        unit = "opencode.service"
    elif kind == "pithagoras":
        path = pathlib.Path("/home/pithagoras/.pi/agent/mcp.json")
        if path.exists():
            config = json.loads(path.read_text(encoding="utf-8"))
            config.get("mcpServers", {}).pop("osr-agentic-memora", None)
            replace(path, json.dumps(config, indent=2) + "\n")
        unit = "pithagoras.service"
    elif kind == "vibe":
        vibe_server(None)
        return
    else:
        path = pathlib.Path("/etc/deepseek-harness/osr.patch.yml")
        if path.exists():
            replace(path, deepseek_overlay(path.read_text(encoding="utf-8"), None))
        unit = "deepseek-harness.service"
    subprocess.run(["systemctl", "try-restart", unit], check=True)


def whoami(url, key, patience=60):
    """The gateway's idea of KEY. Proxmox applies new firewall rules a few
    seconds after they are written, so an unreachable gateway is tried again."""
    request = urllib.request.Request(url + "/osr/v1/whoami", headers={"Authorization": "Bearer " + key})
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
        for name, value in (("url", url + "/mcp"), ("headers.Authorization", "Bearer ${OSR_AGENTIC_MEMORA_KEY}"),
                            ("timeout", "120"), ("enabled", "true")):
            as_agent("hermes", home, binary, "config", "set", "mcp_servers.osr_agentic_memora." + name, value)
        unit = "hermes-gateway.service"
    elif kind == "openclaw":
        home = "/home/openclaw"
        environment(home + "/.openclaw/.env", key)
        server = {"url": url + "/mcp", "transport": "streamable-http",
                  "headers": {"Authorization": "Bearer ${OSR_AGENTIC_MEMORA_KEY}"}}
        with openclaw_stopped():
            as_agent("openclaw", home, home + "/.local/bin/openclaw", "config", "set", "mcp.servers.osr-agentic-memora",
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
    elif kind == "pithagoras":
        environment("/etc/pithagoras-target/pithagoras.env", key)
        path = pathlib.Path("/home/pithagoras/.pi/agent/mcp.json")
        config = json.loads(path.read_text(encoding="utf-8"))
        replace(path, json.dumps(pithagoras_config(config, url), indent=2) + "\n")
        unit = "pithagoras.service"
    elif kind == "vibe":
        environment("/home/vibe/.vibe/.env", key)
        vibe_server(url)
        return
    else:
        raise ValueError("unknown agent kind")
    subprocess.run(["systemctl", "try-restart", unit], check=True)


def main():
    if sys.argv[1] == "remove":
        remove(sys.argv[2])
        return
    kind, url, client = sys.argv[1:]
    key = pathlib.Path("/etc/osr-agentic-memora-client/key").read_text(encoding="utf-8").strip()
    if not key or any(c.isspace() for c in key):
        raise ValueError("the agent Agentic Memora key is missing or invalid")
    who = whoami(url, key)
    if who.get("client") != client or who.get("per_user") is not False:
        raise ValueError("the Agentic Memora gateway did not identify this agent's fixed client")
    configure(kind, url, key)
    print(f"{kind}: Agentic Memora MCP tools connected as {client}")


if __name__ == "__main__":
    main()
