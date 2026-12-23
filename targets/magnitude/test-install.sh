#!/usr/bin/env bash
# Helper-level checks for install-target.sh and model-select.sh. No network,
# packages, services or root needed (test-upgrade.sh runs the whole script).
# The settings below are read by the sourced helpers, not by this file.
# shellcheck disable=SC2034
set -Eeuo pipefail
exec </dev/null
script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
tmp_root=$(mktemp -d "${TMPDIR:-/tmp}/magnitude-install-test.XXXXXX")
trap 'rm -rf -- "$tmp_root"' EXIT
fail() { printf 'FAIL %s\n' "$*" >&2; exit 1; }
passed=0
pass() { passed=$((passed + 1)); printf 'PASS %s\n' "$1"; }
die() { printf 'Error: %s\n' "$*" >&2; exit 1; }

# shellcheck disable=SC1090
source <(awk '/^die\(\) \{/ { capture=1 } /^# End install helpers\./ { capture=0 } capture { print }' "$script_dir/install-target.sh")
# shellcheck source=model-select.sh
source "$script_dir/model-select.sh"
source_dir=$script_dir
MAGNITUDE_RELEASES=https://github.com/magnitudedev/magnitude/releases/download

# --- the pinned release -----------------------------------------------------------
version=$(release_value version)
valid_version "$version" || fail "pinned version $version"
[[ $(release_value source_commit) =~ ^[0-9a-f]{40}$ ]] || fail 'source_commit'
for part in cli engine; do
    [[ $(release_value "${part}_file") == *linux-x64-gnu.tar.gz && $(release_value "${part}_bytes") =~ ^[1-9][0-9]+$ &&
       $(release_value "${part}_sha256") =~ ^[0-9a-f]{64}$ ]] || fail "the $part record"
done
[[ $(release_url 1.2.3 a.tar.gz) == "$MAGNITUDE_RELEASES/%40magnitudedev%2Fcli%401.2.3/a.tar.gz" ]] || fail 'release URL'
for v in latest 1.2 1.2.3.4 '1.2.3;x' 01.2.3 ../1.2.3; do ! valid_version "$v" || fail "accepted version $v"; done
pass 'the tested release is pinned by size and SHA-256'

manifest() {
    python3 -I -c '
import json, sys
sha = "a" * 64
d = {"version": "1.2.3", "tag": "@magnitudedev/cli@1.2.3", "sourceCommit": "b" * 40, "artifacts": [
    {"id": "cli-only-linux-x64-gnu", "filename": "c.tar.gz", "bytes": 5, "sha256": sha},
    {"id": "icn-base-linux-x64-gnu", "filename": "e.tar.gz", "bytes": 6, "sha256": sha, "nativeBuild": "0.1.0+src.x"}]}
exec(sys.argv[1])
print(json.dumps(d))' "$1"
}
[[ $(manifest '' | parse_release_manifest 1.2.3 | grep -c =) == 9 ]] || fail 'a good manifest'
while IFS= read -r change; do
    ! manifest "$change" | parse_release_manifest 1.2.3 >/dev/null 2>&1 || fail "accepted a manifest with $change"
done <<'CHANGES'
d["version"] = "1.2.4"
d["tag"] = "x"
d["artifacts"][0]["filename"] = "../c.tar.gz"
d["artifacts"][0]["sha256"] = "zz"
d["artifacts"][1]["bytes"] = -1
d["artifacts"][1]["nativeBuild"] = "a\"b"
d["artifacts"].pop()
CHANGES
pass 'another release'"'"'s manifest is checked before use'

# --- the catalog -----------------------------------------------------------------------
count=0
while IFS='|' read -r id name quants low high score license; do
    count=$((count + 1))
    [[ $id =~ ^[a-z0-9.-]+$ && -n $name && -n $quants && $low =~ ^[0-9]+\.[0-9]$ && $high =~ ^[0-9]+\.[0-9]$ && $score =~ ^[0-9]+$ && -n $license ]] ||
        fail "catalog row $id"
    (( ${low/./} <= ${high/./} )) || fail "$id sizes"
    magnitude_valid_model "$id" || fail "$id is not valid"
done < <(magnitude_catalog)
(( count >= 10 )) || fail "the catalog has $count rows"
[[ $(magnitude_model_quants qwen3.5-4b | paste -sd' ' -) == 'qwen3.5-4b:gguf:q8 qwen3.5-4b:gguf:q6 qwen3.5-4b:gguf:q5 qwen3.5-4b:gguf:q4' ]] || fail 'quants, largest first'
for good in none auto owner/repo owner/repo:Q4_K_M qwen3.5-4b:gguf:q4 hf:o/r/f.gguf https://huggingface.co/o/r; do
    magnitude_valid_model "$good" || fail "refused $good"
done
for bad in qwen '' '--force' 'a b/c' 'a/$(id)' 'a/../b' '-x/y'; do ! magnitude_valid_model "$bad" || fail "accepted $bad"; done
pass "the catalog ($count models) and model references"

choose() { ( MAGNITUDE_MODEL=$1; magnitude_choose_model false "${2:-}" 2>/dev/null && printf '%s\n' "$MAGNITUDE_MODEL" ); }
[[ $(choose '') == none ]] || fail 'an unattended run downloads a model'
[[ $(choose auto) == auto && $(choose qwen3.5-4b 9000000000) == qwen3.5-4b ]] || fail 'presets'
! choose glm-5.3-flash 9000000000 >/dev/null || fail 'a model larger than the disk'
menu() { ( MAGNITUDE_MODEL=''; magnitude_choose_model true "${2:-}" 2>/dev/null <<< "$1" && printf '%s\n' "$MAGNITUDE_MODEL" ); }
[[ $(menu '') == auto && $(menu n) == none && $(menu 2) == qwen3.5-4b && $(menu o/r:Q4) == o/r:Q4 ]] || fail 'menu answers'
[[ $(menu $'99\nnonsense\nglm-5.3-flash\n1' 9000000000) == lfm3-1.7b ]] || fail 'the menu asks again after an answer it cannot use'
pass 'the model menu: Enter is auto, unattended is none'

# --- settings records --------------------------------------------------------------------
MAGNITUDE_PORT=10100 MAGNITUDE_IDLE_MINUTES=never MAGNITUDE_WEB_APP=false MAGNITUDE_ALLOWED_HOSTS=none
settings_env > "$tmp_root/env"
MAGNITUDE_PORT=1 ; load_settings "$tmp_root/env" && [[ $MAGNITUDE_PORT == 10100 ]] || fail 'load_settings'
echo 'MAGNITUDE_PORT=$(touch '"$tmp_root"'/owned)' >> "$tmp_root/env"
! load_settings "$tmp_root/env" || fail 'loaded an invalid record'
[[ ! -e $tmp_root/owned && $MAGNITUDE_PORT == 10100 ]] || fail 'the record was evaluated'
api_key=0123456789abcdef
[[ $(settings_fingerprint) != *"$api_key"* ]] || fail 'the fingerprint holds the key'
printf 'not json' > "$tmp_root/config.json"
! write_config "$tmp_root/config.json" 1.2.3 2>/dev/null || fail 'overwrote an unreadable config.json'
[[ $(< "$tmp_root/config.json") == 'not json' ]] || fail 'changed an unreadable config.json'
pass 'records are parsed, never run, and hold no key'

# --- the unit --------------------------------------------------------------------------------
unit=$script_dir/magnitude.service
for line in User=magnitude NoNewPrivileges=true ProtectSystem=strict CapabilityBoundingSet= ReadWritePaths=/var/lib/magnitude \
            Restart=always 'ExecStart=/opt/magnitude/cli/current/magnitude serve' \
            Environment=MAGNITUDE_ICN_PATH=/opt/magnitude/inference/current/installation.json; do
    grep -qxF "$line" "$unit" || fail "the unit lacks $line"
done
! grep -qi 'api.key=' "$unit" || fail 'the unit names a key'
pass 'the unit is hardened and runs the current release'

bash "$script_dir/../../tests/lib/check-target-records.sh" "$script_dir/install-target.sh" "$tmp_root/record-failures" ||
    fail 'settings records'
pass 'settings records survive failed and interrupted writes'
printf 'Magnitude install: %s cases passed.\n' "$passed"
