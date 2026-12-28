# shellcheck shell=bash
# Sourced by the RAG, Honcho, Mem0 and Agentic Memora connect-agent.sh: how Open WebUI, which is in the
# router CT and is connected by those targets' provisioners, stands with the
# RAG, Honcho, Mem0 or Agentic Memora CT. Only reads. pct must reach every node (tools/pct-cluster.sh).

# webui_probe ROUTER_CT SERVER_ID: one line about SERVER_ID in Open WebUI's
# saved tool connections, from its database: "none", or URL, enabled (yes, no),
# access (all, some, admins), the number of models it is switched on for and the
# key's SHA-256 ("-" for no key), separated by spaces. Fails when it cannot be read.
webui_probe() {
  pct exec "$1" -- python3 -c '
import hashlib, json, re, sqlite3, sys
name, home = sys.argv[1], "/app/openwebui"
data = re.search(r"(?m)^DATA_DIR=(.+)$", open(home + "/.env").read())
path = (data[1].strip().strip("\"") if data else home + "/data") + "/webui.db"
db = sqlite3.connect("file:" + path + "?mode=ro", uri=True)
row = db.execute("select value from config where key = ?", ("tool_server.connections",)).fetchone()
found = [c for c in (json.loads(row[0]) if row else None) or [] if (c.get("info") or {}).get("id") == name]
if not found:
    print("none")
    sys.exit()
config, key = found[0].get("config") or {}, "".join((found[0].get("key") or "").split())
grants = config.get("access_grants") or []
access = "all" if any(g.get("principal_id") == "*" for g in grants) else "some" if grants else "admins"
models = sum("server:mcp:" + name in ((json.loads(meta or "{}") or {}).get("toolIds") or [])
             for meta, in db.execute("select meta from model"))
print("".join((found[0].get("url") or "-").split()), "yes" if config.get("enable") else "no", access, models,
      hashlib.sha256(key.encode()).hexdigest() if key else "-")
' "$2" </dev/null 2>/dev/null | tr -d '\r'
}

# webui_status SERVER_ID LABEL CT CLIENTS TARGET: print the state of Open WebUI,
# for each router CT in the cluster, as an entry of the agents' list. CLIENTS is
# the command in CT that knows the keys, TARGET the provisioner's directory.
webui_status() {
  local server=$1 label=$2 ct=$3 clients=$4 target=$5 file router node here ip line url enabled access models sha text fix
  ip=$(pct config "$ct" </dev/null 2>/dev/null | sed -nE 's/^net0:.*[ ,:]ip=([0-9.]+)\/.*/\1/p' | head -n 1 || true)
  here=$(pct --osr-node "$ct" </dev/null 2>/dev/null || true)
  fix="run on ${here:-the node of CT $ct}: CT_ID=$ct bash targets/$target/provision-lxc.sh --reconfigure"
  for file in "${PVE_NODES_DIR:-/etc/pve/nodes}"/*/lxc/*.conf; do
    [[ -f $file ]] || continue
    # The first section only: later [snapshot] sections repeat old settings.
    awk '/^\[/ { exit }
         /^tags:/ { sub(/^tags:[[:space:]]*/, ""); if ((";" $0 ";") ~ /[;, ]osr-router[;, ]/) found = 1 }
         END { exit !found }' "$file" || continue
    router=${file##*/}; router=${router%.conf}
    node=${file%/lxc/*}; node=${node##*/}
    if [[ $(pct status "$router" </dev/null 2>/dev/null || true) != *running* ]]; then
      text='not checked: the CT is stopped or its node cannot be reached'
    elif ! line=$(webui_probe "$router" "$server") || [[ -z $line ]]; then
      text='not checked: its settings could not be read'
    elif [[ $line == none ]]; then
      text="not connected: $fix"
    else
      read -r url enabled access models sha <<< "$line"
      if [[ -n $ip && $url =~ ^https?://([0-9.]+)[:/] && ${BASH_REMATCH[1]} != "$ip" ]]; then
        text="connected to another address, $url. To connect it here, $fix"
      elif [[ $sha == - ]] || ! pct exec "$ct" -- "$clients" has openwebui "$sha" </dev/null >/dev/null 2>&1; then
        text="not connected: CT $ct does not know its key; $fix"
      elif [[ $enabled != yes ]]; then
        text="connected, but $label is switched off in Admin Settings > External Tools"
      else
        case $access in
          all) text='connected, for all users' ;;
          some) text='connected, for the users and groups granted there' ;;
          *) text='connected, for administrators only' ;;
        esac
        if [[ $models == 0 ]]; then text+='; on for no model yet: bash tools/webui-model-tools.sh'
        else text+="; on in new chats with $models model$([[ $models == 1 ]] || echo s)"; fi
      fi
    fi
    printf '  open-webui: router CT %s on %s\n      %s\n' "$router" "$node" "$text" >&2
  done
}
