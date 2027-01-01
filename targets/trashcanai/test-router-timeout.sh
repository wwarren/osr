#!/usr/bin/env bash
# read-timeout.py against a fake llama-server, and set-router-timeout.sh with a
# mocked pct. Needs no root, Proxmox, GPU or download.
set -Eeuo pipefail
exec </dev/null
here=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
tmp=$(mktemp -d "${TMPDIR:-/tmp}/trashcanai-timeout-test.XXXXXX")
server=''
trap '[[ -z $server ]] || kill "$server" 2>/dev/null; rm -rf -- "$tmp"' EXIT
passed=0
pass() { printf 'PASS %s\n' "$1"; passed=$((passed + 1)); }
fail() { printf 'FAIL %s\n' "$1" >&2; exit 1; }
has() { [[ $out == *"$1"* ]] || fail "missing: $1"$'\n'"$out"; }

# --- read-timeout.py ------------------------------------------------------------
mkdir -p "$tmp/etc" "$tmp/config"
cat > "$tmp/server.py" <<'PY'
import http.server, json, sys
folder = sys.argv[1]
class Handler(http.server.BaseHTTPRequestHandler):
    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        words = len(body["messages"][0]["content"].split())
        with open(folder + "/asked", "a") as log:
            print(body["model"], words, body["cache_prompt"], self.headers["Authorization"], file=log)
        speeds = json.load(open(folder + "/speeds.json"))
        answer = {"choices": [{}]}
        if body["model"] in speeds:
            answer["timings"] = {"prompt_n": speeds.get("tokens", words), "prompt_per_second": speeds[body["model"]]}
        data = json.dumps(answer).encode()
        self.send_response(200); self.send_header("Content-Length", str(len(data))); self.end_headers()
        self.wfile.write(data)
    def log_message(self, *args): pass
httpd = http.server.HTTPServer(("127.0.0.1", 0), Handler)
open(folder + "/port", "w").write(str(httpd.server_port))
httpd.serve_forever()
PY
python3 "$tmp/server.py" "$tmp" & server=$!
for (( i = 0; i < 100; i++ )); do [[ ! -s $tmp/port ]] || break; sleep 0.1; done
[[ -s $tmp/port ]] || fail 'the fake server did not start'
printf '# Written by install-target.sh\nTRASHCANAI_PORT=%s\n' "$(< "$tmp/port")" > "$tmp/etc/trashcanai.env"
printf 'secret\n' > "$tmp/config/api-key"
cat > "$tmp/config/models.ini" <<'INI'
; Written by install-target.sh; do not edit.
version = 1

[*]
ctx-size = 32768
parallel = 1

[trash-moe-qwen]
load-on-startup = true
model = /m/a.gguf

[trash-vision]
ctx-size = 2048
parallel = 2
INI
measure() { out=$(TRASHCANAI_CONFIG_DIR=$tmp/config TRASHCANAI_ETC_DIR=$tmp/etc python3 "$here/read-timeout.py" 2> "$tmp/err"); }
echo '{"trash-moe-qwen": 60.0, "trash-vision": 100.0}' > "$tmp/speeds.json"
measure || fail "measuring failed: $(< "$tmp/err")"
# 32768 / 60 * 1.5 = 819.2 s, in whole minutes.
[[ $out == 840 ]] || fail "the slowest preset decides: $out"
[[ $(< "$tmp/asked") == $'trash-vision 512 False Bearer secret\ntrash-moe-qwen 1024 False Bearer secret' ]] ||
    fail "requests: $(< "$tmp/asked")"
pass 'the context over the reading speed, with a margin; the start preset is asked last and stays loaded'
echo '{"trash-moe-qwen": 60.0, "trash-vision": 1.0}' > "$tmp/speeds.json"
measure; [[ $out == 1560 ]] || fail "slots share the context: $out"
pass 'parallel slots divide the context'
echo '{"trash-moe-qwen": 60.0}' > "$tmp/speeds.json"
! measure || fail 'a preset without timings was accepted'
echo '{"trash-moe-qwen": 60.0, "trash-vision": 100.0, "tokens": 3}' > "$tmp/speeds.json"
! measure || fail 'a cached prompt was taken for a measurement'
rm "$tmp/config/models.ini"; ! measure || fail 'a CT without presets was accepted'
pass 'no usable measurement is an error, not a guess'

# --- set-router-timeout.sh ------------------------------------------------------
nodes=$tmp/pve/nodes
mkdir -p "$tmp/bin" "$nodes/pve1/lxc" "$tmp/scratch"
printf 'hostname: osr\ntags: osr-router\n' > "$nodes/pve1/lxc/280.conf"
printf 'hostname: mac\ntags: ai;osr-target;trashcanai\n' > "$nodes/pve1/lxc/284.conf"
printf '{"nodename": "pve1", "nodelist": {"pve1": {"id": 1, "online": 1, "ip": "192.0.2.1"}}}\n' > "$tmp/pve/.members"
cat > "$tmp/bin/pct" <<'M'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$MOCK/log"
case "$*" in
    *'--help') cat "$MOCK/help" ;;
    'exec 284 -- python3 -') grep -q 'def reading_speed' && cat "$MOCK/seconds" ;;
    *set-read-timeout*) echo changed ;;
    *) exit 3 ;;
esac
M
chmod +x "$tmp/bin/pct"
echo '  set-read-timeout <seconds>' > "$tmp/help"; echo 840 > "$tmp/seconds"
tool() {  # with the arguments in args
    : > "$tmp/log"
    out=$(env -i "PATH=$tmp/bin:$PATH" "MOCK=$tmp" "TMPDIR=$tmp/scratch" "PVE_ETC=$tmp/pve" "PVE_NODES_DIR=$nodes" OSR_LOCAL_NODE=pve1 \
        bash "$here/set-router-timeout.sh" "${args[@]}" 2>&1)
}
args=()
tool || fail "the tool failed: $out"
has 'Found the TrashCanAI target: CT 284'; has 'Found the router: CT 280'
grep -qx 'exec 280 -- /usr/local/bin/manage-model-servers set-read-timeout 840 --raise-only --apply' "$tmp/log" || fail "$(< "$tmp/log")"
pass 'both CTs are found by tag and the router is raised, never lowered'
args=(--dry-run); tool || fail "$out"
grep -q 'set-read-timeout 840 --raise-only --dry-run$' "$tmp/log" || fail "$(< "$tmp/log")"
args=(); echo 400000 > "$tmp/seconds"; tool || fail "$out"
grep -q 'set-read-timeout 86400 ' "$tmp/log" || fail 'more than a day was asked for'
pass 'a dry run is passed on; a day is the most'
echo 'nonsense' > "$tmp/seconds"; ! tool || fail 'nonsense was accepted'
: > "$tmp/help"; echo 840 > "$tmp/seconds"; ! tool || fail 'an older manager was used'
has 'tools/update-router-services.sh'
! grep -q 'python3 -' "$tmp/log" || fail 'it measured for nothing'
rm "$nodes/pve1/lxc/280.conf"; ! tool || fail 'no router was accepted'
has 'set ROUTER_CT_ID'; ! grep -q set-read-timeout "$tmp/log" || fail 'a router was changed'
pass 'an older manager, a missing router or a bad answer changes nothing'
printf '%d router timeout cases passed.\n' "$passed"
