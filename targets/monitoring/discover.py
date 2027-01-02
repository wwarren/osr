#!/usr/bin/env python3
"""Find what the monitoring target should probe, and the firewall rules that let it.

Runs on the Proxmox host (standard library only). Two subcommands:

  discover.py probes --monitor-ip IP [--self-ct ID] [--listening ID=PORT,PORT ...]
                     [--extra NAME=URL ...] [--nodes-dir DIR] [--firewall-dir DIR]
                     --out probes.json [--summary summary.json]
      Reads every CT configuration in the cluster (DIR/<node>/lxc/<id>.conf),
      keeps the ones tagged osr-router or osr-target, and writes a Prometheus
      file_sd list for the blackbox exporter: one entry per service endpoint in
      CATALOG. The summary says which CTs were found, which were skipped and why,
      and which CT firewalls need a probe rule (their policy_in drops traffic).

  discover.py firewall IN OUT --source IP [--port N ...]
      Rewrites a CT firewall file: every line marked "# osr-monitoring-probe" is
      dropped, then one inbound rule per port from the monitoring CT is added at
      the top of [RULES]. Nothing else in the file changes.
"""
import argparse
import ipaddress
import json
import re
import sys
from pathlib import Path

MARK = "# osr-monitoring-probe"

# Tag -> endpoints: (service, blackbox module, port, path, primary).
# Primary endpoints are always probed. An optional one is probed only when the
# CT was seen listening on its port on a non-loopback address (provision-lxc.sh
# asks local CTs with ss); a CT that could not be asked gets primaries only.
# http_2xx needs a 2xx answer; http_alive takes any answer below 500 (the
# service is up even when it wants a key); tcp_connect only connects.
MODEL_8080 = [("{t}", "http_alive", 8080, "/health", True)]
CATALOG = {
    "osr-router": [
        ("router", "http_2xx", 8000, "/healthz", True),
        ("open-webui", "http_2xx", 8080, "/health", True),
        ("router-grafana", "http_2xx", 3000, "/api/health", False),
    ],
    "ollama": [("ollama", "http_2xx", 11434, "/api/version", True)],
    "llamacpp": [
        ("llamacpp", "http_alive", 11434, "/", True),
        ("llamacpp-dashboard", "http_alive", 8082, "/healthz", False),
    ],
    "airllm": [("airllm", "http_alive", 11434, "/", True)],
    "strata": MODEL_8080,
    "strata-avx": MODEL_8080,
    "polystrata": MODEL_8080,
    "basalt": MODEL_8080,
    "basalt-ada": MODEL_8080,
    "maya": MODEL_8080,
    "xolotl": MODEL_8080,
    "avalon": MODEL_8080,
    "colibri": MODEL_8080,
    "trashcanai": MODEL_8080,
    "kindi": [("kindi", "http_alive", 8093, "/health", True)],
    "magnitude": [("magnitude", "http_alive", 10100, "/health", True)],
    "comfyui": [("comfyui", "http_2xx", 8188, "/system_stats", True)],
    "freellmapi": [("freellmapi", "http_2xx", 3001, "/api/ping", True)],
    "gitea": [("gitea", "http_2xx", 3000, "/api/healthz", True)],
    "mattermost": [("mattermost", "http_2xx", 8065, "/api/v4/system/ping", True)],
    "circuitbreaker": [("circuitbreaker", "tcp_connect", 443, "", True)],
    "honcho": [
        ("honcho-api", "http_alive", 8000, "/health", True),
        ("honcho-mcp", "http_alive", 3000, "/health", False),
    ],
    # /healthz, not /readyz: that one embeds a text, which waits while the
    # CT's own embedding model is busy with an import.
    "rag-mcp": [
        ("rag-api", "http_2xx", 8090, "/healthz", True),
        ("rag-gateway", "http_2xx", 8091, "/health", True),
    ],
    "memora": [("memora", "http_2xx", 8095, "/health", True)],
    "mem0": [("mem0-gateway", "http_2xx", 8888, "/health", True)],
    "agentic-memora": [("agentic-memora-gateway", "http_2xx", 8096, "/health", True)],
    "open-terminal": [("open-terminal", "http_alive", 8000, "/health", True)],
    # Agents: every endpoint is optional (each can be switched off).
    "hermes": [
        ("hermes-api", "http_alive", 8642, "/health", False),
        ("hermes-direct", "http_alive", 8765, "/healthz", False),
        # The gateway's Webapp on 9119 (hermes-dashboard on an older Hermes);
        # the name stays, so its history and alerts carry on.
        ("hermes-dashboard", "http_alive", 9119, "/", False),
    ],
    "openclaw": [
        ("openclaw-control", "http_alive", 18789, "/", False),
        ("openclaw-direct", "http_alive", 8765, "/healthz", False),
    ],
    "deepseek-harness": [
        ("deepseek-harness-web", "http_alive", 3080, "/", True),
        ("deepseek-harness-api", "http_alive", 3081, "/", False),
    ],
    "opencode": [
        ("opencode-web", "http_alive", 4096, "/", True),
        ("opencode-api", "http_alive", 4097, "/", False),
    ],
    "pithagoras": [
        ("pithagoras-web", "http_alive", 4100, "/", True),
        ("pithagoras-api", "http_alive", 4101, "/", False),
    ],
    # No web UI, only the optional chat endpoint.
    "vibe": [("vibe-api", "http_alive", 4111, "/", False)],
    "mqtt": [
        ("mqtt", "tcp_connect", 1883, "", False),
        ("mqtts", "tcp_connect", 8883, "", False),
    ],
}
MODULES = {"http_2xx", "http_alive", "tcp_connect"}
NAME_RE = re.compile(r"^[a-z0-9][a-z0-9-]{0,62}$")


def first_section(text):
    """The CT's current settings: everything before the first [snapshot]."""
    lines = []
    for line in text.splitlines():
        if line.startswith("["):
            break
        lines.append(line)
    return lines


def parse_conf(text):
    conf = {}
    for line in first_section(text):
        key, sep, value = line.partition(":")
        if sep and key and not key.startswith("#"):
            conf[key.strip()] = value.strip()
    return conf


def conf_tags(conf):
    return [t for t in re.split(r"[;, ]+", conf.get("tags", "")) if t]


def conf_ip(conf):
    match = re.search(r"(?:^|,)ip=([0-9.]+)/[0-9]+", conf.get("net0", ""))
    if not match:
        return None
    try:
        return str(ipaddress.IPv4Address(match.group(1)))
    except ValueError:
        return None


def read_cts(nodes_dir):
    """[(id, node, conf)] for every CT configuration under nodes_dir."""
    cts = []
    for path in sorted(Path(nodes_dir).glob("*/lxc/*.conf")):
        if not path.stem.isdigit():
            continue
        try:
            text = path.read_text(encoding="utf-8", errors="replace")
        except OSError:
            continue
        cts.append((path.stem, path.parent.parent.name, parse_conf(text)))
    return sorted(cts, key=lambda c: int(c[0]))


def firewall_blocks_inbound(text):
    """Does this CT firewall file drop unknown inbound traffic?"""
    section = ""
    for line in text.splitlines():
        line = line.strip()
        if line.startswith("[") and line.endswith("]"):
            section = line[1:-1].upper()
            continue
        if section == "OPTIONS" and re.match(r"^policy_in:\s*(DROP|REJECT)\s*$", line, re.I):
            return True
    return False


def parse_listening(values):
    """--listening ID=PORT,PORT (or ID= for none) -> {id: set(ports)}."""
    seen = {}
    for value in values:
        ct, sep, ports = value.partition("=")
        if not sep or not ct.isdigit():
            raise SystemExit(f"--listening takes ID=PORT[,PORT...]: {value!r}")
        seen[ct] = {int(p) for p in ports.split(",") if p.strip().isdigit()}
    return seen


def parse_extra(values):
    """--extra NAME=http(s)://host:port/path | NAME=tcp://host:port -> entries."""
    entries = []
    for value in values:
        name, sep, url = value.partition("=")
        if not sep or not NAME_RE.match(name):
            raise SystemExit(f"--extra takes NAME=URL with a lower-case name: {value!r}")
        match = re.match(r"^(https?|tcp)://([A-Za-z0-9.-]+):([0-9]{1,5})(/[^\s]*)?$", url)
        if not match or not 0 < int(match.group(3)) < 65536:
            raise SystemExit(f"--extra {name}: use http(s)://host:port/path or tcp://host:port, not {url!r}")
        scheme, host, port, path = match.groups()
        if scheme == "tcp":
            if path:
                raise SystemExit(f"--extra {name}: a tcp:// address takes no path")
            entries.append((name, "tcp_connect", f"{host}:{port}"))
        else:
            entries.append((name, "http_2xx", f"{scheme}://{host}:{port}{path or '/'}"))
    return entries


def endpoint(module, ip, port, path):
    return f"{ip}:{port}" if module == "tcp_connect" else f"http://{ip}:{port}{path}"


def discover(cts, firewalls, self_ct, listening, extra):
    probes, found, skipped, fw_ports = [], [], [], {}
    for ct, node, conf in cts:
        if ct == self_ct or conf.get("template") == "1":
            continue
        tags = conf_tags(conf)
        if "osr-router" in tags:
            target = "osr-router"
        elif "monitoring" in tags:
            continue  # a monitoring CT watches itself on loopback
        elif "osr-target" in tags:
            target = next((t for t in tags if t in CATALOG and t != "osr-router"), None)
            if target is None:
                skipped.append({"ct": ct, "node": node, "reason": "no known target tag", "tags": tags})
                continue
        else:
            continue
        ip = conf_ip(conf)
        if ip is None:
            skipped.append({"ct": ct, "node": node, "target": target,
                            "reason": "no static IPv4 address in net0 (DHCP?)"})
            continue
        ports_open = listening.get(ct)
        services = []
        for service, module, port, path, primary in CATALOG[target]:
            service = service.format(t=target)
            if not primary and (ports_open is None or port not in ports_open):
                continue
            services.append(service)
            probes.append({
                "targets": [endpoint(module, ip, port, path)],
                "labels": {
                    "__param_module": module,
                    "service": service,
                    "osr_target": "router" if target == "osr-router" else target,
                    "ct": ct,
                    "node": node,
                    "ct_name": conf.get("hostname", ""),
                },
            })
            if firewall_blocks_inbound(firewalls.get(ct, "")):
                fw_ports.setdefault(ct, set()).add(port)
        found.append({"ct": ct, "node": node, "target": target, "ip": ip,
                      "name": conf.get("hostname", ""), "services": services,
                      "listening_known": ports_open is not None})
    for name, module, address in extra:
        probes.append({"targets": [address],
                       "labels": {"__param_module": module, "service": name, "osr_target": "extra"}})
    summary = {"found": found, "skipped": skipped,
               "firewall": {ct: sorted(ports) for ct, ports in sorted(fw_ports.items(), key=lambda i: int(i[0]))}}
    return probes, summary


def rewrite_firewall(text, source, ports):
    """Drop our marked rules, then add one per port at the top of [RULES]."""
    ipaddress.IPv4Address(source)
    kept = [line for line in text.splitlines() if not line.rstrip().endswith(MARK)]
    rules = [f"IN ACCEPT -source {source}/32 -p tcp -dport {port} -log nolog {MARK}"
             for port in sorted(set(ports))]
    if not rules:
        return "\n".join(kept).rstrip("\n") + "\n" if kept else ""
    for index, line in enumerate(kept):
        if line.strip().upper() == "[RULES]":
            kept[index + 1:index + 1] = rules
            break
    else:
        kept += ["", "[RULES]"] + rules
    return "\n".join(kept).rstrip("\n") + "\n"


def cmd_probes(args):
    ipaddress.IPv4Address(args.monitor_ip)
    cts = read_cts(args.nodes_dir)
    firewalls = {}
    for ct, _node, _conf in cts:
        path = Path(args.firewall_dir) / f"{ct}.fw"
        try:
            firewalls[ct] = path.read_text(encoding="utf-8", errors="replace")
        except OSError:
            pass
    probes, summary = discover(cts, firewalls, args.self_ct, parse_listening(args.listening),
                               parse_extra(args.extra))
    # Firewall files that still carry a rule of ours but need none now.
    for ct, text in firewalls.items():
        if ct not in summary["firewall"] and any(line.rstrip().endswith(MARK) for line in text.splitlines()):
            summary["firewall"][ct] = []
    Path(args.out).write_text(json.dumps(probes, indent=2) + "\n", encoding="utf-8")
    if args.summary:
        Path(args.summary).write_text(json.dumps(summary, indent=2) + "\n", encoding="utf-8")
    return 0


def cmd_firewall(args):
    text = Path(args.input).read_text(encoding="utf-8") if Path(args.input).exists() else ""
    Path(args.output).write_text(rewrite_firewall(text, args.source, args.port), encoding="utf-8")
    return 0


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    sub = parser.add_subparsers(dest="command", required=True)
    probes = sub.add_parser("probes")
    probes.add_argument("--monitor-ip", required=True)
    probes.add_argument("--self-ct", default="")
    probes.add_argument("--listening", action="append", default=[])
    probes.add_argument("--extra", action="append", default=[])
    probes.add_argument("--nodes-dir", default="/etc/pve/nodes")
    probes.add_argument("--firewall-dir", default="/etc/pve/firewall")
    probes.add_argument("--out", required=True)
    probes.add_argument("--summary")
    probes.set_defaults(func=cmd_probes)
    firewall = sub.add_parser("firewall")
    firewall.add_argument("input")
    firewall.add_argument("output")
    firewall.add_argument("--source", required=True)
    firewall.add_argument("--port", type=int, action="append", default=[])
    firewall.set_defaults(func=cmd_firewall)
    args = parser.parse_args(argv)
    return args.func(args)


if __name__ == "__main__":
    sys.exit(main())
