#!/usr/bin/env bash
# Repository consistency checks: things that broke before and must not again.
#
#   * the installer's embedded service files match the repo (single source of truth)
#   * the installer-owned code list matches what the installer actually embeds
#   * no CRLF line endings in text files (bash cannot run them)
#   * no secrets in the version-controlled env files
#   * LiteLLM runs from its own venv with the [proxy] extra

# Never read the caller's stdin: a prompt under test that is not fed input
# explicitly would otherwise block forever when run from a pipe or CI runner.
exec </dev/null

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "${HERE}/.." && pwd)"
INSTALLER="${1:-${ROOT}/open-smart-router-install.sh}"
# shellcheck source=lib/assert.sh
source "${HERE}/lib/assert.sh"

describe embedded_copies
out="$(python3 "${ROOT}/tools/sync-embedded.py" --check 2>&1)"; rc=$?
assert_eq "installer heredocs match the repo files" "0" "$rc"
[[ $rc -eq 0 ]] || printf '%s\n' "$out" >&2

describe installer_owned_list
eval "$(sed -n '/^INSTALLER_OWNED_CODE=(/,/^)/p' "$INSTALLER")"
# Windows Python emits CRLF even when invoked from Git Bash.
embedded="$(python3 "${ROOT}/tools/sync-embedded.py" --list | tr -d '\r' | sort)"
owned="$(printf '%s\n' "${INSTALLER_OWNED_CODE[@]}" | sort)"
# Every embedded file except the tunables (*.ini) must be installer-owned...
missing="$(comm -23 <(grep -v '\.ini$' <<< "$embedded") <(printf '%s\n' "$owned"))"
assert_eq "every embedded code file is updated on re-install" "" "$missing"
# ...and every owned entry must be something the installer really ships.
extra="$(comm -13 <(printf '%s\n' "$embedded") <(printf '%s\n' "$owned" | grep -v 'requirements\.lock$'))"
assert_eq "no owned entry the installer does not ship" "" "$extra"
assert_fail "tunables stay seed-if-missing" grep -qx 'services/osr-router/router.ini' <<< "$owned"

# scan_tracked_text MODE (crlf | mojibake | encoding): print offending files.
# Lists the tracked files with git; outside a git checkout (a tarball, the
# update stage) it walks the tree instead. Any failure to list or read exits
# non-zero, and the callers assert that status, so a broken scan can never
# report "ok".
scan_tracked_text() {
  python3 - "$ROOT" "$1" <<'PY'
import os
import pathlib
import subprocess
import sys

root = pathlib.Path(sys.argv[1])
mode = sys.argv[2]
SKIP_DIRS = {".git", "__pycache__", ".pytest_cache", ".ruff_cache"}


def listed():
    if (root / ".git").exists():
        try:
            out = subprocess.check_output(["git", "ls-files", "--cached", "-z"], cwd=root)
        except (OSError, subprocess.CalledProcessError) as exc:
            sys.exit(f"scan_tracked_text: git ls-files failed: {exc}")
        return [p.decode("utf-8", "surrogateescape") for p in out.split(b"\0") if p]
    names = []
    for here, dirs, files in os.walk(root):
        dirs[:] = [d for d in dirs if d not in SKIP_DIRS and not d.startswith(".venv")]
        names += [os.path.relpath(os.path.join(here, f), root) for f in files]
    return names


for name in sorted(listed()):
    path = root / name
    if not path.is_file():
        continue
    data = path.read_bytes()
    if b"\0" in data:
        continue
    if mode == "crlf" and b"\r" in data:
        print(name)
        continue
    try:
        decoded = data.decode("utf-8")
    except UnicodeDecodeError:
        if mode == "encoding":
            print(name)
        continue
    if mode == "mojibake" and ("\u00e2\u20ac" in decoded or "\u00c3" in decoded):
        print(name)
PY
}

describe line_endings
crlf="$(scan_tracked_text crlf)"; rc=$?
assert_eq "the CRLF scan ran" "0" "$rc"
assert_eq "no CRLF text files" "" "$crlf"
assert_file_contains "root .gitattributes forces LF" "eol=lf" "${ROOT}/.gitattributes"

describe suite_stdin_guard
# A suite without the guard hands the terminal to the scripts it runs, and one
# unfed prompt then blocks it forever.
suite_files="$(find "${ROOT}/tests" "${ROOT}/targets" -name 'test-*.sh' -type f | sort)"
assert_ne "the suite scan finds files" "" "$suite_files"
unguarded=""
while IFS= read -r suite_file; do
  grep -qE '^exec </dev/null([[:space:]]|$)' "$suite_file" || unguarded+="${suite_file#"$ROOT"/} "
done <<< "$suite_files"
assert_eq "every shell suite closes stdin (exec </dev/null)" "" "$unguarded"

describe text_encoding
# A UTF-8 file re-saved through Windows-1252 can acquire double-encoded text.
# Scan tracked text, including this test file, without embedding those bytes.
mojibake="$(scan_tracked_text mojibake)"; rc=$?
assert_eq "the double-encoding scan ran" "0" "$rc"
assert_eq "no Windows-1252 double-encoded text" "" "$mojibake"
not_utf8="$(scan_tracked_text encoding)"; rc=$?
assert_eq "the UTF-8 scan ran" "0" "$rc"
assert_eq "text files are valid UTF-8" "" "$not_utf8"

describe secrets
for f in "${ROOT}"/env/*.env; do
  assert_fail "$(basename "$f") has no deploy token" grep -Eq '^GITEA_DEPLOY_TOKEN=.+' "$f"
  assert_fail "$(basename "$f") has no webhook URL"  grep -Eq '^MATTERMOST_WEBHOOK_URL=.+' "$f"
  assert_fail "$(basename "$f") has no router API key" grep -Eq '^ROUTER_API_KEY=.+' "$f"
done
assert_file_contains "the monitor loads the secrets file" \
  "EnvironmentFile=-/app/router/secrets.env" "${ROOT}/services/osr-monitor/osr-monitor.service"

describe unit_hardening
for unit in "${ROOT}"/services/*/*.service "${ROOT}"/targets/*/*.service; do
  assert_file_contains "$(basename "$unit") is ProtectSystem=strict" "ProtectSystem=strict" "$unit"
  assert_file_contains "$(basename "$unit") drops capabilities" "CapabilityBoundingSet=" "$unit"
done

describe inference_targets
for dir in "${ROOT}"/targets/*/; do
  name=$(basename "$dir")
  assert_fail "targets/${name} is not a nested git repository" test -e "${dir}.git"
  # FreeLLMAPI's CT is its container image (a Proxmox OCI-image CT): there is
  # no guest to install into, so its provisioner does the whole job.
  if [[ $name == freellmapi ]]; then
    assert_fail "targets/${name} has no guest installer (the CT is the image)" test -e "${dir}install-target.sh"
  else
    assert_ok "targets/${name} has an install-target.sh" test -f "${dir}install-target.sh"
  fi
  assert_ok "targets/${name} has a provision-lxc.sh" test -f "${dir}provision-lxc.sh"
done
dropin="${ROOT}/targets/ollama/ollama-target.conf"
assert_file_contains "the Ollama drop-in is ProtectSystem=strict" "ProtectSystem=strict" "$dropin"
assert_file_contains "the Ollama drop-in drops capabilities" "CapabilityBoundingSet=" "$dropin"
assert_file_contains "the Ollama drop-in runs unprivileged" "User=ollama" "$dropin"
assert_ok "the Ollama target starts from the community script" \
  grep -q 'community-scripts/ProxmoxVE/main/ct/ollama.sh' "${ROOT}/targets/ollama/provision-lxc.sh"
comfy="${ROOT}/targets/comfyui"
assert_file_contains "the ComfyUI drop-in is ProtectSystem=strict" "ProtectSystem=strict" "${comfy}/comfyui-target.conf"
assert_file_contains "the ComfyUI drop-in drops capabilities" "CapabilityBoundingSet=" "${comfy}/comfyui-target.conf"
assert_file_contains "the ComfyUI drop-in runs unprivileged" "User=comfyui" "${comfy}/comfyui-target.conf"
assert_ok "the ComfyUI drop-in replaces the community unit's root ExecStart" grep -qx 'ExecStart=' "${comfy}/comfyui-target.conf"
assert_ok "and keeps every writable ComfyUI folder in its state directory" \
  grep -q -- '--base-directory /var/lib/comfyui-target' "${comfy}/comfyui-target.conf"
assert_ok "the ComfyUI target starts from the community script" \
  grep -q 'community-scripts/ProxmoxVE/main/ct/comfyui.sh' "${comfy}/provision-lxc.sh"
# ComfyUI has no authentication: its CT must drop what the firewall does not admit.
assert_ok "the ComfyUI target firewalls its port" grep -q 'policy_in: DROP' "${comfy}/provision-lxc.sh"
airllm="${ROOT}/targets/airllm"
assert_ok "the AirLLM target installs from a hash lock" grep -q -- '--require-hashes' "${airllm}/install-target.sh"
assert_fail "the AirLLM requirements are exact pins" grep -Eq '^[A-Za-z].*(>=|~=|<)' "${airllm}/requirements.txt"
pin="$(sed -nE 's/^airllm==([^[:space:]#]+).*/\1/p' "${airllm}/requirements.txt")"
assert_ok "the AirLLM lock matches its pin" grep -q "^airllm==${pin} " "${airllm}/requirements.lock"

describe upgrade_contract
# Every target's upgrade follows one contract (ARCHITECTURE.md §16): the
# rollback restores configuration as well as code, is health-checked, and
# says when it failed too. The behaviour itself is exercised by each target's
# own tests; this keeps a new or edited target from silently dropping a part.
for name in strata strata-avx basalt basalt-ada maya xolotl avalon kindi colibri polystrata magnitude trashcanai; do
  t="${ROOT}/targets/${name}/install-target.sh"
  assert_ok "${name}: stages the settings of a good install" grep -q 'stage_record "\$[A-Z_]*ETC_DIR/installed-env" settings_env' "$t"
  assert_ok "${name}: publishes installed settings durably" grep -q 'publish_record "\$env_temporary" "\$[A-Z_]*ETC_DIR/installed-env"' "$t"
  assert_eq "${name}: locks before loading settings" saved_settings "$(sed -n '/^acquire_install_lock$/{n;p;}' "$t")"
  assert_fail "${name}: git fetch keeps its housekeeping in the foreground (no detached lock holder)" \
    bash -c "grep -E 'as_service git .*fetch' '$t' | grep -qv 'gc.autoDetach=false -c maintenance.autoDetach=false'"
  assert_ok "${name}: as_service closes the installer lock for its command" grep -q '{install_lock_fd}>&-' "$t"
  assert_ok "${name}: snapshots the unit before changing it" grep -q 'STATE_DIR/rollback.service" || return 1' "$t"
  assert_ok "${name}: the snapshot is removed after a success or a rollback" test "$(grep -c '^ *clear_snapshot$' "$t")" -ge 2
  assert_ok "${name}: a failed rollback keeps the snapshot" grep -q 'the snapshot is kept in' "$t"
  assert_fail "${name}: no snapshot is written under /etc" grep -q 'ETC_DIR/rollback-runtime.tar.new" \.' "$t"
  assert_ok "${name}: rollback restores the recorded settings" grep -q 'if load_settings "\$[A-Z_]*ETC_DIR/installed-env"; then' "$t"
  assert_ok "${name}: rollback restores its runnable snapshot" grep -q 'restore_runtime "\$previous"' "$t"
  assert_ok "${name}: the settings record is parsed, never sourced" grep -q 'printf -v "\$key"' "$t"
  assert_fail "${name}: the settings record is never sourced" grep -Eq '(source|\.) "?\$[A-Z_]*ETC_DIR/installed-env' "$t"
  assert_ok "${name}: a failed rollback is reported" grep -q 'Rollback to \$previous failed too' "$t"
  assert_ok "${name}: a fetch failure stops nothing" grep -q 'was not stopped or changed' "$t"
done
for name in llamacpp airllm; do
  t="${ROOT}/targets/${name}/install-target.sh"
  assert_ok "${name}: settings files are set aside before they are edited" grep -q 'stash_copy "\$TARGET_E' "$t"
  assert_ok "${name}: rollback is health-checked" grep -q 'did not become healthy either' "$t"
done
assert_ok "ollama: rollback is health-checked" \
  grep -q 'did not answer either' "${ROOT}/targets/ollama/install-target.sh"
ot="${ROOT}/targets/open-terminal/install-target.sh"
assert_ok "open-terminal: rollback restores every saved file" grep -q 'cp -p -- "\$saved/file.\$i" "\${snapshot\[i\]}"' "$ot"
assert_ok "open-terminal: rollback removes files the run added" grep -q 'rm -f -- "\${snapshot\[i\]:?}"' "$ot"
assert_ok "open-terminal: the earlier shared-workspace unit is in the snapshot" grep -q 'snapshot+=("\$OT_ETC/clients.json" "\$UNIT_DIR/\$LEGACY_UNIT")' "$ot"
# Configuration must not change before the new venv is ready (a refused tag or
# dependency drift would otherwise leave a new port behind).
env_line=$(grep -n 'content_of "\$from" > "\$dest.new"' "$ot" | head -n1 | cut -d: -f1)
venv_line=$(grep -n 'pip install --no-cache-dir --no-deps' "$ot" | head -n1 | cut -d: -f1)
assert_ok "open-terminal: configuration is written after the venv is built" \
  test "${env_line:-0}" -gt "${venv_line:-999999}"
# With set -E an ERR trap also fires inside ( ... ) subshells; a rollback trap
# must act only in the main shell, or a failure there rolls back twice.
for t in "${ROOT}"/targets/*/install-target.sh; do
  name=$(basename "$(dirname "$t")")
  assert_fail "${name}: every ERR rollback trap is guarded against subshells" \
    bash -c "grep -E \"trap '.*rollback.*' ERR\" '$t' | grep -qv 'BASHPID'"
done
for dir in "${ROOT}"/targets/*/; do
  name=$(basename "$dir")
  # Hermes and OpenClaw (agent clients), Honcho (memory infrastructure), and the Gitea and Mattermost services
  # are upgraded by their own updaters (hermes update, openclaw update, the
  # community script, apt); the inference-target rollback contract does not
  # apply to them. Circuit Breaker is upgraded by its upstream installer, which
  # backs up its database first and puts the previous runtime back when the new
  # one fails its self-test; a failed migration is restored from that backup
  # (restore.sh), and tools/upgrade-all.sh snapshots the CT beforehand.
  case $name in hermes|openclaw|honcho|gitea|mattermost|circuitbreaker) continue ;; esac
  if [[ $name == strata-avx ]]; then
    for file in families.sh strata.service; do
      assert_ok "strata-avx has Strata's ${file}" cmp -s "${ROOT}/targets/strata/${file}" "${dir}${file}"
    done
    assert_eq "strata-avx pins Strata's commit" \
      "$(grep '^STRATA_DEFAULT_COMMIT=' "${ROOT}/targets/strata/install-target.sh")" \
      "$(grep '^STRATA_DEFAULT_COMMIT=' "${dir}install-target.sh")"
    # The AVX guest changes setup invocation and defaults only. Its upgrade
    # and rollback paths are the same functions exercised by Strata's tests.
    for function_name in do_upgrade snapshot_runtime restore_runtime clear_snapshot apply_checkout; do
      assert_eq "strata-avx shares Strata's ${function_name} behavior" \
        "$(python3 "${ROOT}/tests/lib/extract-functions.py" "${ROOT}/targets/strata/install-target.sh" --only "$function_name" | tail -n +2)" \
        "$(python3 "${ROOT}/tests/lib/extract-functions.py" "$dir/install-target.sh" --only "$function_name" | tail -n +2)"
    done
    continue
  fi
  # Code lines of the target's tests (comments do not count as a test).
  tests_code="cat '${dir}'test-*.sh | grep -vE '^[[:space:]]*#'"
  upgrader="${dir}install-target.sh"
  [[ -f $upgrader ]] || upgrader="${dir}provision-lxc.sh"   # freellmapi: no guest installer
  if grep -qE -- '--upgrade\)' "$upgrader"; then
    assert_ok "${name}: a test runs --upgrade" bash -c "${tests_code} | grep -q -- '--upgrade'"
  fi
  assert_ok "${name}: a test checks a rollback that succeeds" bash -c "${tests_code} | grep -qE 'running.* again'"
  assert_ok "${name}: a test checks a rollback that fails too" \
    bash -c "${tests_code} | grep -qE 'did not (become healthy|answer|come back) either|failed too'"
  # An upgrade with nothing to change leaves the target alone, and a test says so.
  assert_ok "${name}: an unchanged upgrade does nothing" grep -q 'nothing to do' "$upgrader"
  assert_ok "${name}: and a test checks it" bash -c "grep -lq 'nothing to do' '${dir}'test-*.sh"
done

describe pct_create_umask
# Proxmox extracts an unprivileged CT template with the caller's umask; under a
# script-wide umask 077 the mapped root user cannot open the rootfs and
# pct create fails ("tar: /var/lib/lxc/<id>/rootfs: Cannot open: Permission
# denied"). Every provisioner that creates a CT scopes umask 022 to it.
for p in "${ROOT}"/targets/*/provision-lxc.sh; do
  name=$(basename "$(dirname "$p")")
  grep -vE '^[[:space:]]*#' "$p" | grep -qE 'pct create|create=\(pct create' || continue
  assert_ok "${name}: pct create runs under umask 022" grep -qE 'umask 022' "$p"
  assert_fail "${name}: never runs the create command under the script's umask" \
    grep -qE '^[[:space:]]*(run )?"\$\{create\[@\]\}"[[:space:]]*$' "$p"
done

describe maya_update_switch
# Maya's dashboard can fast-forward its own checkout (About > Updates) when the
# server was started through maya.py, which maya.service does. That would move
# /opt/maya off install-target.sh's pinned commit and its rollback ref, so the
# unit must switch the updater off, and nothing may switch it back on: an
# EnvironmentFile= value would override the Environment= line.
maya="${ROOT}/targets/maya"
assert_ok "maya.service turns the dashboard updater off" \
  grep -qx 'Environment=MAYA_UPDATE_CHECK=0' "${maya}/maya.service"
assert_eq "and sets MAYA_UPDATE_CHECK nowhere else" "1" \
  "$(grep -c 'MAYA_UPDATE_CHECK' "${maya}/maya.service" | tr -d ' ')"
assert_fail "the unit does not unset it" grep -q '^UnsetEnvironment=.*MAYA_UPDATE_CHECK' "${maya}/maya.service"
assert_fail "the generated maya.env cannot override it" grep -q 'MAYA_UPDATE_CHECK' "${maya}/install-target.sh"
assert_ok "CI checks the update switch against the pinned upstream code" \
  grep -q 'targets/maya/test-pinned-run-script.py' "${ROOT}/.gitea/workflows/tests.yml"

describe xolotl_target
# The Xolotl target downloads ~372 GB from Hugging Face and serves an API key
# from a config file: keep its weights pinned and its key out of the unit.
xolotl="${ROOT}/targets/xolotl"
assert_ok "every weight URL names a commit of its repository" \
  awk '!/^#/ && NF && $2 != "join" && $6 !~ /^https:\/\/huggingface\.co\/[^ ]+\/resolve\/[0-9a-f]{40}\// { exit 1 }' "${xolotl}/xolotl-weights.txt"
assert_ok "every weight has a hash" \
  awk '!/^#/ && NF && $5 !~ /^(sha256:[0-9a-f]{64}|git:[0-9a-f]{40})$/ { exit 1 }' "${xolotl}/xolotl-weights.txt"
assert_fail "the unit carries no key" grep -qi 'api.key' <(grep -v '^#' "${xolotl}/xolotl.service")
assert_ok "the unit leaves the checkout read-only" grep -qx 'ReadWritePaths=/var/lib/xolotl /dev/shm' "${xolotl}/xolotl.service"
pin="$(< "${xolotl}/upstream-commit.txt")"
assert_ok "the Xolotl default pin is a full commit" grep -Eq '^[0-9a-f]{40}$' "${xolotl}/upstream-commit.txt"
assert_ok "the README names the tested pin" grep -q "$pin" "${xolotl}/README.md"
assert_ok "CI fetches the default pin" grep -q 'targets/xolotl/upstream-commit.txt' "${ROOT}/.gitea/workflows/tests.yml"
assert_ok "CI checks the target against the pinned upstream code" \
  grep -q 'targets/xolotl/test-pinned-upstream.py' "${ROOT}/.gitea/workflows/tests.yml"

describe avalon_target
# The Avalon target downloads ~90 GiB from Hugging Face and reads its API key
# from a file: keep its weights pinned to one revision and its key out of the
# unit and its environment, and its ROCm repository pinned to AMD's key.
avalon="${ROOT}/targets/avalon"
assert_ok "every weight URL names a commit of its repository" \
  awk '!/^#/ && NF && $5 !~ /^https:\/\/huggingface\.co\/[^ ]+\/resolve\/[0-9a-f]{40}\// { exit 1 }' "${avalon}/avalon-weights.txt"
assert_ok "every weight has a hash" \
  awk '!/^#/ && NF && $4 !~ /^(sha256:[0-9a-f]{64}|git:[0-9a-f]{40})$/ { exit 1 }' "${avalon}/avalon-weights.txt"
assert_eq "one revision for every weight" 1 \
  "$(grep -vE '^(#|dflash2 )' "${avalon}/avalon-weights.txt" | grep -oE '/resolve/[0-9a-f]{40}/' | sort -u | wc -l | tr -d ' ')"
assert_fail "the unit carries no key" grep -qi 'api.key' <(grep -v '^#' "${avalon}/avalon.service")
assert_ok "the key reaches llama-server as a file" grep -q -- '--api-key-file "\$(key_file)"' "${avalon}/install-target.sh"
assert_fail "and never as --api-key" grep -qE -- '--api-key[^-]' "${avalon}/install-target.sh"
assert_ok "the unit leaves the checkout read-only" grep -qx 'ReadWritePaths=/var/lib/avalon /dev/shm' "${avalon}/avalon.service"
assert_ok "ROCm's repository key is checked against AMD's fingerprint" \
  grep -qx 'ROCM_KEY_FINGERPRINT=CA8BB4727A47B4D09B4EE8969386B48A1A693C5C' "${avalon}/rocm-toolkit.sh"
assert_ok "the web UI is neither built nor downloaded" grep -q -- '-DLLAMA_USE_PREBUILT_UI=OFF' "${avalon}/install-target.sh"
pin="$(< "${avalon}/upstream-commit.txt")"
assert_ok "the Avalon default pin is a full commit" grep -Eq '^[0-9a-f]{40}$' "${avalon}/upstream-commit.txt"
assert_ok "the README names the tested pin" grep -q "$pin" "${avalon}/README.md"
assert_ok "CI fetches the default pin" grep -q 'targets/avalon/upstream-commit.txt' "${ROOT}/.gitea/workflows/tests.yml"
assert_ok "CI checks the target against the pinned upstream code" \
  grep -q 'targets/avalon/test-pinned-upstream.py' "${ROOT}/.gitea/workflows/tests.yml"

describe kindi_target
# The Kindi target downloads pinned model files and CUDA 10.2, builds a venv
# from hash locks and keeps its API key in Kindi's config file only.
kindi="${ROOT}/targets/kindi"
assert_ok "every weight URL names a commit of its repository" \
  awk '!/^#/ && NF && $5 !~ /^https:\/\/huggingface\.co\/[^ ]+\/resolve\/[0-9a-f]{40}\// { exit 1 }' "${kindi}/kindi-weights.txt"
assert_ok "every weight has a SHA-256" \
  awk '!/^#/ && NF && $4 !~ /^sha256:[0-9a-f]{64}$/ { exit 1 }' "${kindi}/kindi-weights.txt"
assert_fail "the unit carries no key" grep -qi 'api.key' <(grep -v '^#' "${kindi}/kindi.service")
assert_ok "the unit leaves the checkout read-only" grep -qx 'ReadWritePaths=/var/lib/kindi /dev/shm' "${kindi}/kindi.service"
assert_ok "the venv is built from a hash lock" grep -q 'pip sync --quiet --require-hashes' "${kindi}/install-target.sh"
assert_ok "and uv from its own" grep -q -- '--no-deps --require-hashes' "${kindi}/install-target.sh"
for lock in requirements-cpu.lock requirements-cuda.lock uv.lock; do
  assert_ok "${lock} pins every package with a hash" \
    awk '/^[A-Za-z0-9]/ { if ($0 !~ /^[A-Za-z0-9_.-]+==[^ ]+ \\$/) exit 1; n++ } /--hash=sha256:/ { h++ } END { exit !(n && h >= n) }' "${kindi}/${lock}"
done
assert_ok "the CUDA 10.2 runfile is checked against NVIDIA's published MD5" \
  grep -qx 'CUDA_RUNFILE_MD5=${CUDA_RUNFILE_MD5:-3d816c583759efa8567a92c1a2af90db}' "${kindi}/cuda-toolkit.sh"
assert_ok "and installed as the toolkit only" grep -q 'sh "$runfile" --silent --toolkit ' "${kindi}/cuda-toolkit.sh"
pin="$(< "${kindi}/upstream-commit.txt")"
assert_ok "the Kindi default pin is a full commit" grep -Eq '^[0-9a-f]{40}$' "${kindi}/upstream-commit.txt"
assert_ok "the README names the tested pin" grep -q "$pin" "${kindi}/README.md"
assert_ok "CI fetches the default pin" grep -q 'targets/kindi/upstream-commit.txt' "${ROOT}/.gitea/workflows/tests.yml"
assert_ok "CI checks the target against the pinned upstream code" \
  grep -q 'targets/kindi/test-pinned-upstream.py' "${ROOT}/.gitea/workflows/tests.yml"

describe colibri_target
# The Colibri target builds a pinned commit, never downloads a model, and gives
# coli serve its key through a root-only EnvironmentFile (never argv).
colibri="${ROOT}/targets/colibri"
pin="$(sed -n 's/^COLIBRI_DEFAULT_COMMIT=\([0-9a-f]\{40\}\)$/\1/p' "${colibri}/install-target.sh")"
assert_ok "the Colibri default pin is a full commit" test "${#pin}" -eq 40
assert_eq "the provisioner pins the same commit" "$pin" \
  "$(sed -n 's/^COLIBRI_DEFAULT_COMMIT=\([0-9a-f]\{40\}\)$/\1/p' "${colibri}/provision-lxc.sh")"
assert_ok "the README names the tested pin" grep -q "$pin" "${colibri}/README.md"
assert_ok "CI fetches the default pin" grep -q 'targets/colibri/install-target.sh)' "${ROOT}/.gitea/workflows/tests.yml"
assert_ok "CI checks the target against the pinned upstream code" \
  grep -q 'targets/colibri/test-pinned-upstream.py' "${ROOT}/.gitea/workflows/tests.yml"
assert_ok "the unit loads the key from secrets.env" grep -qx 'EnvironmentFile=/etc/colibri-target/secrets.env' "${colibri}/colibri.service"
assert_fail "the unit names no key file" grep -q '/api-key' <(grep -v '^#' "${colibri}/colibri.service")
assert_fail "the launcher never puts the key on a command line" grep -qE -- '--api-key "\$api_key"|\( *--api-key' "${colibri}/install-target.sh"
assert_ok "the router knows the colibri kind" grep -q '"colibri": {"prefix": "colibri+", "key_env": "COLIBRI_API_KEY"' "${ROOT}/services/osr-router/router.py"
assert_ok "the installer offers the target with its key" grep -q "'colibri|model|.*|colibri+http://@IP@:@PORT@|colibri|optional:nvidia,amd,intel'" "$INSTALLER"
for agent in hermes openclaw opencode pithagoras vibe; do
  assert_ok "${agent} reaches colibri servers" grep -q '"kindi", "colibri"' "${ROOT}/targets/${agent}/provision-lxc.sh"
done
for agent in hermes openclaw opencode pithagoras vibe honcho; do
  assert_ok "${agent} copies the Colibri key" grep -q 'KINDI_API_KEY|COLIBRI_API_KEY' "${ROOT}/targets/${agent}/provision-lxc.sh"
done

describe polystrata_target
# The PolyStrata target fetches a pinned commit, keeps its settings apart from
# upstream's STRATA_* variables, and gives the router its own key kind.
polystrata="${ROOT}/targets/polystrata"
pin="$(sed -n 's/^POLYSTRATA_DEFAULT_COMMIT=\([0-9a-f]\{40\}\)$/\1/p' "${polystrata}/install-target.sh")"
assert_ok "the PolyStrata default pin is a full commit" test "${#pin}" -eq 40
assert_eq "the provisioner pins the same commit" "$pin" \
  "$(sed -n 's/^POLYSTRATA_DEFAULT_COMMIT=\([0-9a-f]\{40\}\)$/\1/p' "${polystrata}/provision-lxc.sh")"
assert_eq "the upstream check pins the same commit" "$pin" \
  "$(sed -n 's/^PIN = "\([0-9a-f]\{40\}\)"$/\1/p' "${polystrata}/test-pinned-upstream.py")"
assert_ok "the README names the tested pin" grep -q "$pin" "${polystrata}/README.md"
for wf in .github .gitea; do
  assert_ok "${wf} CI checks the target against the pinned upstream code" \
    grep -q 'targets/polystrata/test-pinned-upstream.py' "${ROOT}/${wf}/workflows/tests.yml"
done
assert_fail "the installer sets no STRATA_ variable of its own" \
  grep -qE '^\s*(export )?STRATA_[A-Z_]+=' "${polystrata}/install-target.sh"
assert_ok "the unit runs the generated launcher" grep -qxF 'ExecStart=/bin/sh ${POLYSTRATA_RUN_SCRIPT}' "${polystrata}/polystrata.service"
assert_fail "the unit names no key" grep -q 'api-key\|API_KEY' "${polystrata}/polystrata.service"
assert_ok "the router knows the polystrata kind" grep -q '"polystrata": {"prefix": "polystrata+", "key_env": "POLYSTRATA_API_KEY"' "${ROOT}/services/osr-router/router.py"
assert_ok "the monitor knows it" grep -q '"polystrata": {"prefix": "polystrata+", "key_env": "POLYSTRATA_API_KEY"' "${ROOT}/services/osr-monitor/monitor.py"
assert_ok "the installer offers the target with its key" grep -q "'polystrata|model|.*|polystrata+http://@IP@:@PORT@|polystrata|required:nvidia'" "$INSTALLER"
for agent in hermes openclaw opencode pithagoras vibe; do
  assert_ok "${agent} reaches polystrata servers" grep -q '"colibri", "polystrata"' "${ROOT}/targets/${agent}/provision-lxc.sh"
done
for agent in hermes openclaw opencode pithagoras vibe honcho; do
  assert_ok "${agent} copies the PolyStrata key" grep -q 'COLIBRI_API_KEY|POLYSTRATA_API_KEY' "${ROOT}/targets/${agent}/provision-lxc.sh"
done
for dispatch in hermes/direct-dispatch.py honcho/direct_dispatch.py; do
  assert_ok "${dispatch} sends PolyStrata its key" grep -q '"polystrata": "POLYSTRATA_API_KEY"' "${ROOT}/targets/${dispatch}"
done

describe pithagoras_target
# The Pithagoras target builds a pinned release from source, checked against
# the commit its tag must name, and every connector knows the agent.
pithagoras="${ROOT}/targets/pithagoras"
pin="$(sed -n 's/^DEFAULT_PITHAGORAS_VERSION=//p' "${pithagoras}/install-target.sh")"
assert_ok "the pinned release is exact" grep -qE '^[0-9]+\.[0-9]+\.[0-9]+$' <<< "$pin"
assert_eq "the provisioner pins the same release" "$pin" \
  "$(sed -n 's/^DEFAULT_PITHAGORAS_VERSION=//p' "${pithagoras}/provision-lxc.sh")"
pin_commit="$(sed -n 's/^DEFAULT_PITHAGORAS_COMMIT=\([0-9a-f]\{40\}\)$/\1/p' "${pithagoras}/install-target.sh")"
assert_ok "its commit is a full one" test "${#pin_commit}" -eq 40
assert_ok "the README names both" grep -qF "$pin_commit" "${pithagoras}/README.md"
for target in honcho rag-mcp memora mem0 agentic-memora; do
  assert_ok "${target} connects Pithagoras" grep -qF '(hermes|openclaw|opencode|deepseek-harness|pithagoras|vibe)' "${ROOT}/targets/${target}/connect-agent.sh"
done

describe vibe_target
# The Vibe target installs a pinned PyPI release whose packages its lock names
# by hash, and every connector knows the agent.
vibe="${ROOT}/targets/vibe"
pin="$(sed -n 's/^DEFAULT_VIBE_VERSION=//p' "${vibe}/install-target.sh")"
assert_ok "the pinned release is exact" grep -qE '^[0-9]+\.[0-9]+\.[0-9]+$' <<< "$pin"
assert_eq "the provisioner pins the same release" "$pin" \
  "$(sed -n 's/^DEFAULT_VIBE_VERSION=//p' "${vibe}/provision-lxc.sh")"
assert_ok "the lock is for that release" grep -q "^mistral-vibe==${pin}\b" "${vibe}/requirements.lock"
assert_ok "with hashes" grep -q -- '--hash=sha256:[0-9a-f]\{64\}' "${vibe}/requirements.lock"
assert_ok "the README names it" grep -qF "$pin" "${vibe}/README.md"
for target in honcho rag-mcp memora mem0 agentic-memora; do
  assert_ok "${target} connects Vibe" grep -qF '(hermes|openclaw|opencode|deepseek-harness|pithagoras|vibe)' "${ROOT}/targets/${target}/connect-agent.sh"
done

describe magnitude_target
# The Magnitude target installs a prebuilt release by checksum, never through
# upstream's install.sh, and keeps it from updating itself.
magnitude="${ROOT}/targets/magnitude"
release="$(sed -n 's/^version=//p' "${magnitude}/magnitude-release.txt")"
pin="$(sed -n 's/^source_commit=//p' "${magnitude}/magnitude-release.txt")"
assert_eq "both archives are pinned by SHA-256" 2 "$(grep -cE '^(cli|engine)_sha256=[0-9a-f]{64}$' "${magnitude}/magnitude-release.txt")"
assert_ok "the source commit is a full commit" test "${#pin}" -eq 40
assert_ok "the README names the tested release" grep -q "\*\*${release}\*\*" "${magnitude}/README.md"
assert_ok "and its commit" grep -q "$pin" "${magnitude}/README.md"
for f in install-target.sh provision-lxc.sh; do
  assert_ok "${f}'s help names the tested release" grep -q "MAGNITUDE_VERSION=${release} " "${magnitude}/${f}"
done
for wf in .github .gitea; do
  assert_ok "${wf} CI checks the target against the pinned upstream code" \
    grep -q 'targets/magnitude/test-pinned-upstream.py' "${ROOT}/${wf}/workflows/tests.yml"
done
assert_fail "upstream's install script is never run" grep -rqE 'magnitude\.dev/install' "${magnitude}" --include=*.sh
assert_ok "its own updates are off" grep -qF 'config["autoDownloadUpdates"] = False' "${magnitude}/install-target.sh"
assert_fail "the service cannot write its release" grep -q '^ReadWritePaths=.*/opt' "${magnitude}/magnitude.service"
assert_ok "the router knows the magnitude kind" grep -q '"magnitude": {"prefix": "magnitude+", "key_env": "MAGNITUDE_API_KEY"' "${ROOT}/services/osr-router/router.py"
assert_ok "the monitor knows it" grep -q '"magnitude": {"prefix": "magnitude+", "key_env": "MAGNITUDE_API_KEY"' "${ROOT}/services/osr-monitor/monitor.py"
assert_ok "the installer offers the target with its key and API path" grep -q "'magnitude|model|.*|magnitude+http://@IP@:@PORT@/inference|magnitude|optional:nvidia,amd,intel'" "$INSTALLER"
for agent in hermes openclaw opencode pithagoras vibe; do
  assert_ok "${agent} reaches magnitude servers" grep -q '"polystrata", "magnitude"' "${ROOT}/targets/${agent}/provision-lxc.sh"
done
for agent in hermes openclaw opencode pithagoras vibe honcho; do
  assert_ok "${agent} copies the Magnitude key" grep -q 'POLYSTRATA_API_KEY|MAGNITUDE_API_KEY' "${ROOT}/targets/${agent}/provision-lxc.sh"
done
for dispatch in hermes/direct-dispatch.py honcho/direct_dispatch.py; do
  assert_ok "${dispatch} sends Magnitude its key" grep -q '"magnitude": "MAGNITUDE_API_KEY"' "${ROOT}/targets/${dispatch}"
done

describe trashcanai_target
# The TrashCanAI target takes upstream's preset file only: none of its scripts
# runs, the options are allowlisted, llama.cpp and every model are pinned.
trashcanai="${ROOT}/targets/trashcanai"
for file in upstream-commit.txt llama-commit.txt; do
  pin="$(< "${trashcanai}/${file}")"
  assert_ok "${file} is a full commit" grep -Eq '^[0-9a-f]{40}$' "${trashcanai}/${file}"
  assert_ok "the README names ${file}'s commit" grep -q "$pin" "${trashcanai}/README.md"
done
assert_ok "model URLs are pinned to a commit" \
  awk '!/^#/ && NF && $5 !~ /^https:\/\/huggingface\.co\/[^ ]+\/resolve\/[0-9a-f]{40}\// { exit 1 }' "${trashcanai}/trashcanai-weights.txt"
assert_ok "and have a SHA-256" \
  awk '!/^#/ && NF && $4 !~ /^sha256:[0-9a-f]{64}$/ { exit 1 }' "${trashcanai}/trashcanai-weights.txt"
assert_fail "upstream's scripts are never run" grep -Eq '(serve|setup|tune|install)[a-z-]*\.sh' <(grep -v '^ *#' "${trashcanai}/install-target.sh" | grep 'TRASHCANAI_DIR')
assert_ok "the key reaches the server as a file" grep -q -- '--api-key-file /etc/trashcanai/api-key ' "${trashcanai}/trashcanai.service"
assert_ok "the server downloads nothing itself" grep -q -- '--offline' "${trashcanai}/trashcanai.service"
assert_ok "the unit leaves the checkout read-only" grep -qx 'ReadWritePaths=/var/lib/trashcanai' "${trashcanai}/trashcanai.service"
for wf in .github .gitea; do
  assert_ok "${wf} CI fetches the pin and checks the target against it" \
    grep -q 'targets/trashcanai/test-pinned-upstream.py' "${ROOT}/${wf}/workflows/tests.yml"
done
assert_ok "the router knows the trashcanai kind" grep -q '"trashcanai": {"prefix": "trashcanai+", "key_env": "TRASHCANAI_API_KEY"' "${ROOT}/services/osr-router/router.py"
assert_ok "the monitor knows it" grep -q '"trashcanai": {"prefix": "trashcanai+", "key_env": "TRASHCANAI_API_KEY"' "${ROOT}/services/osr-monitor/monitor.py"
assert_ok "the installer offers the target with its key" grep -q "'trashcanai|model|.*|trashcanai+http://@IP@:@PORT@|trashcanai|'" "$INSTALLER"
for agent in hermes openclaw opencode pithagoras vibe; do
  assert_ok "${agent} reaches trashcanai servers" grep -q '"magnitude", "trashcanai")' "${ROOT}/targets/${agent}/provision-lxc.sh"
done
for agent in hermes openclaw opencode pithagoras vibe honcho mem0 memora agentic-memora; do
  assert_ok "${agent} copies the TrashCanAI key" grep -q 'MAGNITUDE_API_KEY|TRASHCANAI_API_KEY)' "${ROOT}/targets/${agent}/provision-lxc.sh"
done
for dispatch in hermes/direct-dispatch.py honcho/direct_dispatch.py; do
  assert_ok "${dispatch} sends TrashCanAI its key" grep -q '"trashcanai": "TRASHCANAI_API_KEY"' "${ROOT}/targets/${dispatch}"
done

describe venv_permissions
# Venvs are built after the secret-bearing tree (umask 077); the service account
# must still be able to run them (litellm-proxy failed with 203/EXEC otherwise).
tree_umask="$(grep -n '^umask 077$' "$INSTALLER" | head -n1 | cut -d: -f1)"
reset_umask="$(grep -n '^umask 022$' "$INSTALLER" | head -n1 | cut -d: -f1)"
first_venv="$(grep -n 'run_ct python3 -m venv' "$INSTALLER" | head -n1 | cut -d: -f1)"
assert_ok "umask is reset to 022 before the first venv is built" \
  test "${tree_umask:-0}" -lt "${reset_umask:-0}" -a "${reset_umask:-0}" -lt "${first_venv:-0}"
assert_ok "the LiteLLM venv is made readable after install" \
  grep -q 'chmod -R u+rwX,go+rX,go-w /app/litellm' "$INSTALLER"

describe single_management_tool
# install/manage-model-servers.sh is the only copy. A second file of the same
# name (the old repo-root launcher) drifted from it once, and was later copied
# over the real tool in a container by mistake.
assert_ok "install/manage-model-servers.sh exists" test -f "${ROOT}/install/manage-model-servers.sh"
assert_fail "no manage-model-servers.sh in the repo root" test -e "${ROOT}/manage-model-servers.sh"
others="$(cd "$ROOT" && find . -name 'manage-model-servers*' -not -path './.git/*' -not -path ./install/manage-model-servers.sh -not -path './tests/*')"
assert_eq "no other copy anywhere in the tree" "" "$others"

describe honcho_dispatch_copy
# Honcho's proxy imports the Hermes dispatcher from its own directory; the copy
# must stay the same file, or a fix to one would silently miss the other.
assert_ok "targets/honcho/direct_dispatch.py is the same as targets/hermes/direct-dispatch.py" \
  cmp -s "${ROOT}/targets/honcho/direct_dispatch.py" "${ROOT}/targets/hermes/direct-dispatch.py"
assert_contains "the proxy unit runs it from a directory of its own" \
  "/usr/local/lib/honcho-proxy/honcho-proxy.py" "$(cat "${ROOT}/targets/honcho/honcho-proxy.service")"

describe rag_target
# The RAG CT's own embedding model is Honcho's: one reviewed pin of llama.cpp
# and of the model file, in two installers.
for key in llama_ref llama_commit embedding_file embedding_file_url; do
  honcho_pin="$(sed -n "s/^${key}=//p" "${ROOT}/targets/honcho/install-target.sh" | sed 's/\${HONCHO_/${/')"
  assert_ne "Honcho pins ${key}" "" "$honcho_pin"
  assert_eq "RAG has Honcho's ${key}" "$honcho_pin" "$(sed -n "s/^${key}=//p" "${ROOT}/targets/rag-mcp/install-target.sh" | sed 's/\${RAG_/${/')"
done
assert_ok "the RAG venv is built from a hash lock" grep -q -- '--require-hashes --no-deps' "${ROOT}/targets/rag-mcp/install-target.sh"
for pin in $(sed -E 's/\[[a-z]+\]//' "${ROOT}/services/rag/requirements.in"); do
  assert_ok "the RAG lock has ${pin}" grep -q "^${pin} " "${ROOT}/services/rag/requirements.lock"
done
assert_ok "the MCP server is bound to loopback, by no setting" grep -qx '    mcp_host: str = "127.0.0.1"' "${ROOT}/services/rag/osr_rag/config.py"
assert_fail "the gateway unit has no embedding key" grep -q '^EnvironmentFile=.*embedding' "${ROOT}/targets/rag-mcp/osr-rag-gateway.service"
assert_fail "the RAG defaults hold no key" grep -qE '^RAG_[A-Z_]*KEY=' "${ROOT}/env/rag.env"
assert_ok "CI runs the RAG service tests" grep -q 'run-tests.sh --strict rag-service' "${ROOT}/.gitea/workflows/tests.yml"

describe memora_target
# Its embedding model is Honcho's too, and its tests run against the Memora
# commit the installer pins.
for key in llama_ref llama_commit embedding_file embedding_file_url; do
  honcho_pin="$(sed -n "s/^${key}=//p" "${ROOT}/targets/honcho/install-target.sh" | sed 's/\${HONCHO_/${/')"
  assert_eq "Memora has Honcho's ${key}" "$honcho_pin" "$(sed -n "s/^${key}=//p" "${ROOT}/targets/memora/install-target.sh" | sed 's/\${MEMORA_/${/')"
done
memora_commit="$(sed -n 's/^memora_commit=//p' "${ROOT}/targets/memora/install-target.sh")"
assert_ok "Memora is pinned to a full commit" grep -qxE '[0-9a-f]{40}' <<< "$memora_commit"
assert_ok "CI tests the service against that commit" grep -q "fetch --depth 1 https://github.com/microsoft/Memora.git ${memora_commit}" "${ROOT}/.gitea/workflows/tests.yml"
assert_ok "and runs its suite" grep -q 'run-tests.sh --strict memora-service' "${ROOT}/.gitea/workflows/tests.yml"
assert_ok "the Memora venv is built from a hash lock" grep -q -- '--require-hashes --no-deps' "${ROOT}/targets/memora/install-target.sh"
for pin in $(sed -E '/^#/d; s/\[[a-z]+\]//; s/ *#.*//' "${ROOT}/services/memora/requirements.in"); do
  assert_ok "the Memora lock has ${pin}" grep -q "^${pin} " "${ROOT}/services/memora/requirements.lock"
done
assert_fail "the Memora defaults hold no key" grep -qE '^MEMORA_[A-Z_]*KEY=' "${ROOT}/env/memora.env"
assert_file_contains "what Memora prints, which quotes memories, is not logged" 'StandardOutput=null' "${ROOT}/targets/memora/osr-memora.service"
assert_fail "the memory service cannot read the model servers' keys" grep -q 'backend-keys\|proxy.settings' "${ROOT}/targets/memora/osr-memora.service"
describe mem0_target
assert_ok "targets/mem0/direct_dispatch.py is the same as targets/hermes/direct-dispatch.py" \
  cmp -s "${ROOT}/targets/mem0/direct_dispatch.py" "${ROOT}/targets/hermes/direct-dispatch.py"
for key in llama_ref llama_commit embedding_file embedding_file_url embedding_file_sha256; do
  honcho_pin="$(sed -n "s/^${key}=//p" "${ROOT}/targets/honcho/install-target.sh" | sed 's/\${HONCHO_/${/')"
  assert_ne "Honcho pins ${key}" "" "$honcho_pin"
  assert_eq "Mem0 has Honcho's ${key}" "$honcho_pin" "$(sed -n "s/^${key}=//p" "${ROOT}/targets/mem0/install-target.sh" | sed 's/\${MEM0_/${/')"
done
mem0_ref="$(sed -n 's/^mem0_ref=v//p' "${ROOT}/targets/mem0/install-target.sh")"
assert_ne "Mem0 is pinned" "" "$mem0_ref"
assert_ok "the locked library is the release its server is from" grep -q "^mem0ai==${mem0_ref} " "${ROOT}/targets/mem0/requirements.lock"
for pin in $(grep -oE '^[a-z0-9-]+(\[[a-z]+\])?==[0-9.]+' "${ROOT}/targets/mem0/requirements.in" | sed -E 's/\[[a-z]+\]//'); do
  assert_ok "the Mem0 lock has ${pin}" grep -q "^${pin} " "${ROOT}/targets/mem0/requirements.lock"
done
assert_file_contains "Mem0's server is bound to loopback, by no setting" 'host="127.0.0.1"' "${ROOT}/targets/mem0/mem0-server.py"
assert_file_contains "CI runs the pinned Mem0" 'targets/mem0/test-pinned-upstream.py' "${ROOT}/.gitea/workflows/tests.yml"

describe agentic_memora_target
am="${ROOT}/targets/agentic-memora"
assert_ok "targets/agentic-memora/direct_dispatch.py is the same as targets/hermes/direct-dispatch.py" \
  cmp -s "${am}/direct_dispatch.py" "${ROOT}/targets/hermes/direct-dispatch.py"
for key in llama_ref llama_commit embedding_file embedding_file_url embedding_file_sha256; do
  honcho_pin="$(sed -n "s/^${key}=//p" "${ROOT}/targets/honcho/install-target.sh" | sed 's/\${HONCHO_/${/')"
  assert_eq "Agentic Memora has Honcho's ${key}" "$honcho_pin" "$(sed -n "s/^${key}=//p" "${am}/install-target.sh" | sed 's/\${AGENTIC_MEMORA_/${/')"
done
assert_ok "agentic-box/memora is pinned to a full commit" grep -qxE 'memora_commit=[0-9a-f]{40}' "${am}/install-target.sh"
assert_ok "of a release" grep -qxE 'memora_ref=v[0-9.]+' "${am}/install-target.sh"
assert_ok "its venv is built from a hash lock" grep -q -- '--require-hashes --no-deps' "${am}/install-target.sh"
for name in $(grep -oE '^[A-Za-z0-9-]+' "${am}/requirements.in" | tr '[:upper:]' '[:lower:]'); do
  assert_ok "the Agentic Memora lock has ${name}" grep -q "^${name}==" "${am}/requirements.lock"
done
assert_file_contains "its server is bound to loopback, by no setting" 'host="127.0.0.1"' "${am}/agentic-memora-server.py"
assert_file_contains "CI runs the pinned agentic-box/memora" 'targets/agentic-memora/test-pinned-upstream.py' "${ROOT}/.gitea/workflows/tests.yml"

describe litellm_venv
req="${ROOT}/services/litellm-proxy/requirements.txt"
assert_ok "requirements pin the [proxy] extra" grep -Eq '^litellm\[proxy\]==' "$req"
assert_file_contains "unit runs from its own venv" "/app/litellm/venv/bin/litellm" \
  "${ROOT}/services/litellm-proxy/litellm-proxy.service"
lock="${ROOT}/services/litellm-proxy/requirements.lock"
assert_ok "a hash lock exists" test -f "$lock"
pin="$(sed -nE 's/^litellm\[proxy\]==([^[:space:]#]+).*/\1/p' "$req")"
assert_ok "the lock matches the pin" grep -q "^litellm==${pin} " "$lock"
assert_fail "the lock never contains the compromised releases" grep -Eq '^litellm==1\.82\.[78] ' "$lock"
router_venv="$(sed -n '/python3 -m venv \/app\/router\/venv/,/Installing LiteLLM/p' "$INSTALLER")"
assert_not_contains "the router venv no longer installs litellm" "litellm-proxy/requirements" "$router_venv"
ci="${ROOT}/.gitea/workflows/tests.yml"
assert_ok "CI builds the retry test's LiteLLM from the hash lock" \
  grep -q 'pip install --require-hashes -r services/litellm-proxy/requirements.lock' "$ci"
assert_ok "CI runs the retry test under that LiteLLM" grep -q 'LITELLM_PYTHON: .*/.venv-litellm/bin/python' "$ci"
assert_ok "the runner registers the retry test" grep -q 'test-litellm-retries.py.*LITELLM_PYTHON' "${ROOT}/tests/run-tests.sh"
assert_ok "CI checks Honcho's model-client timeout at the pinned release" \
  grep -q 'targets/honcho/test-pinned-upstream.py' "$ci"

describe target_tags
# tools/upgrade-all.sh finds the router by its osr-router tag and each target by
# osr-target plus the target's name. Every tag list a provisioner sets (pct
# create --tags, a community script's var_tags, pve_ensure_tags) must say the
# same, and a community-script target must re-apply its tags after the script.
eval "$(sed -n '/^TARGET_ORDER=(/,/)/p' "${ROOT}/tools/upgrade-all.sh")"
assert_ok "upgrade-all.sh lists its targets" test "${#TARGET_ORDER[@]}" -gt 0
for dir in "${ROOT}"/targets/*/; do
  name=$(basename "$dir")
  [[ -f ${dir}provision-lxc.sh && $name != hcom ]] || continue
  assert_contains "upgrade-all.sh upgrades the ${name} target" " ${name} " " ${TARGET_ORDER[*]} "
done
for name in "${TARGET_ORDER[@]}"; do
  provisioner="${ROOT}/targets/${name}/provision-lxc.sh"
  if [[ $name == strata || $name == strata-avx ]]; then
    plan=$(CT_ID=241 TEMPLATE=local:vztmpl/debian-13-standard_13.0-1_amd64.tar.zst \
      STORAGE=local-lvm IP_CIDR=192.0.2.41/24 GATEWAY=192.0.2.1 \
      PVE_ACCEPT_DEFAULTS=true PVE_CONFIRM=false bash "$provisioner" --dry-run 2>&1)
    assert_contains "${name} tags its CT" "osr-target\\;${name}" "$plan"
    continue
  fi
  lists="$( { grep -oE -- "--tags '[^']*'" "$provisioner" | sed -E "s/^--tags '(.*)'$/\1/"
              grep -oE 'var_tags=[^" ]*' "$provisioner" | sed 's/^var_tags=//'
              grep -oE 'pve_ensure_tags "\$CT_ID" [a-z0-9 -]*' "$provisioner" |
                sed -E 's/^pve_ensure_tags "\$CT_ID" //; s/ +$//; s/ /;/g'; } | sort -u)"
  assert_ok "${name} tags its CT" test -n "$lists"
  if [[ $lists != "ai;ai-model;osr-target;${name}" && $lists != "ai;ai-tools;osr-target;${name}" ]]; then
    _fail "${name} tags its CT with osr-target and ${name}, the same everywhere" \
      "ai;ai-model;osr-target;${name} or ai;ai-tools;osr-target;${name}" "$(tr '\n' ' ' <<< "$lists")"
  else
    _pass "${name} tags its CT with osr-target and ${name}, the same everywhere"
  fi
  if grep -q 'var_tags=' "$provisioner"; then
    assert_ok "${name} re-applies its tags after the community script" grep -q '^ *pve_ensure_tags "\$CT_ID"' "$provisioner"
  fi
done
assert_ok "the router CT is tagged osr-router" grep -qE -- '-tags "([^"]*;)?osr-router(;[^"]*)?"' "$INSTALLER"

# env/router.env says where things are; what the installer writes there must be
# read by something, and the sample in the repository must show the same keys.
describe env_settings
template="$(sed -n '/^cat > "\${REPO_DIR}\/env\/router.env" <<EOF$/,/^EOF$/p' "$INSTALLER")"
written="$(grep -oE '^[A-Z][A-Z0-9_]*=' <<< "$template" | tr -d '=')"
sample="$(grep -oE '^[A-Z][A-Z0-9_]*=' "${ROOT}/env/router.env" | tr -d '=')"
assert_ok "the installer's router.env template is found" test -n "$written"
assert_eq "the sample env/router.env has the installer's keys, in its order" "$written" "$sample"
readers=("${ROOT}/services/osr-router/router.py" "${ROOT}/services/osr-monitor/monitor.py"
         "${ROOT}/install/manage-model-servers.sh")
for key in $written KEEP_ALIVE_REFRESH_SECONDS; do
  case $key in
    CLOUD_*_MODELS) pattern='CLOUD_[{%]' ;;     # read by name pattern, per provider
    *) pattern="\\b${key}\\b" ;;
  esac
  assert_ok "${key} is read by the router, the monitor or the manager" grep -Eq "$pattern" "${readers[@]}"
done
for key in LITELLM_HEALTH_URL LITELLM_URL MODEL_SERVER_COUNT MONITOR_INTERVAL_SECONDS; do
  assert_not_contains "the installer no longer writes ${key}" "${key}=" "$template"
done
assert_fail "a comment in the template cannot expand anything" grep -Eq '^#.*[$`]' <<< "$template"
for name in $(sed -n '/^ENV_OVERRIDES = (/,/^)/p' "${ROOT}/services/osr-monitor/monitor.py" | grep -oE '"(MONITOR|KEEP)_[A-Z_]+"' | tr -d '"'); do
  assert_ok "configuration guide names the monitor override ${name}" grep -q "$name" "${ROOT}/CONFIGURATION.md"
done

describe router_requirements
req="${ROOT}/services/osr-router/requirements.txt"
for package in fastapi uvicorn httpx uvloop httptools; do
  assert_ok "the router pins ${package} exactly" grep -Eq "^${package}==[0-9][0-9A-Za-z.]*( *;.*)?$" "$req"
done
assert_fail "uvicorn's extras are not pulled in wholesale" grep -q 'uvicorn\[' "$req"
for package in uvloop httptools; do
  assert_ok "${package} is skipped where it has no wheel" grep -Eq "^${package}==.*; *sys_platform == \"linux\" and \(platform_machine" "$req"
done
unit="${ROOT}/services/open-webui/open-webui.service"
assert_fail "a router restart does not restart Open WebUI" grep -Eq '^(Requires|BindsTo|PartOf)=.*osr-router' "$unit"
assert_ok "Open WebUI still starts the router, and after it" bash -c \
  "grep -Eq '^Wants=.*osr-router\.service' '$unit' && grep -Eq '^After=.*osr-router\.service' '$unit'"

# Gitea reads .gitea/workflows, GitHub .github/workflows: one workflow, two
# places, kept identical so neither forge runs a stale copy.
describe ci_workflows
assert_ok "the GitHub workflow is the Gitea workflow" \
  cmp -s "${ROOT}/.gitea/workflows/tests.yml" "${ROOT}/.github/workflows/tests.yml"
assert_file_contains "CI installs Node.js for configure.test.mjs" "actions/setup-node@" "${ROOT}/.gitea/workflows/tests.yml"
assert_file_contains "CI runs the suites strictly" "tests/run-tests.sh --strict" "${ROOT}/.gitea/workflows/tests.yml"

# Every companion in the installer's target table waits for the Open WebUI
# admin key (provision_selected_targets), so the installation guide must
# name each of them. A new companion needs a name here and in that sentence.
describe readme_admin_key_companions
sentence="$(tr '\n' ' ' < "${ROOT}/INSTALLATION.md" | grep -oE 'Companions that register with Open +WebUI +\([^)]*\) +need an Open WebUI +admin API key' | tr -s ' ')"
assert_ok "installation guide names the companions that need the admin key" test -n "$sentence"
companions="$(sed -n "/^target_table() {/,/^}/p" "$INSTALLER" | grep -oE "'[a-z0-9-]+\|companion\|" | sed -E "s/^'([a-z0-9-]+)\|.*/\1/")"
assert_ok "the installer's target table lists companions" test -n "$companions"
listed="${sentence#*(}"; listed=", ${listed%%)*},"
for name in $companions; do
  case $name in
    honcho) label='Honcho' ;; hermes) label='Hermes' ;; openclaw) label='OpenClaw' ;;
    deepseek-harness) label='DeepSeek Harness' ;; opencode) label='OpenCode' ;; pithagoras) label='Pithagoras' ;; vibe) label='Vibe' ;;
    open-terminal) label='Open Terminal' ;; rag-mcp) label='RAG' ;; memora) label='Memora' ;; mem0) label='Mem0' ;; agentic-memora) label='Agentic Memora' ;; comfyui) label='ComfyUI' ;;
    *) label="(no installation guide name for ${name})" ;;
  esac
  assert_contains "installation guide lists ${name} among the admin-key companions" ", ${label}," "$listed"
done
count="$(grep -o ',' <<< "${listed#, }" | wc -l)"
assert_eq "and no target that is not a companion" "$(wc -w <<< "$companions" | tr -d ' ')" "$count"

describe router_metrics_stack
metrics_setup="${ROOT}/install/setup-metrics.sh"
assert_ok "metrics setup is valid bash" bash -n "$metrics_setup"
assert_file_contains "Prometheus uses a protected router key" 'credentials_file: ${KEY_FILE}' "$metrics_setup"
assert_file_contains "Prometheus only listens on loopback" '--web.listen-address=127.0.0.1:9090' "$metrics_setup"
assert_file_contains "the package Prometheus listener is masked" 'systemctl mask prometheus.service' "$metrics_setup"
assert_file_contains "metrics storage has a size limit" '--storage.tsdb.retention.size=512MB' "$metrics_setup"
assert_file_contains "Grafana does not allow anonymous access" 'GF_AUTH_ANONYMOUS_ENABLED=false' "$metrics_setup"
assert_file_contains "apply refreshes the Prometheus key" 'setup-metrics.sh" sync-key' "${ROOT}/install/manage-model-servers.sh"
assert_ok "Prometheus is installed without its recommended node exporter" \
  grep -q 'apt-get install -y --no-install-recommends ca-certificates wget prometheus' "$metrics_setup"
assert_file_contains "the installer can leave the metrics stack out" 'INSTALL_METRICS' "$INSTALLER"
assert_file_contains "the installer configures host temperatures" 'tools/setup-temperature-exporter.sh' "$INSTALLER"
assert_file_contains "host sensors have a separate scrape key" 'credentials_file: /etc/prometheus/osr-sensors-key' "$metrics_setup"
assert_ok "host exporter setup is valid bash" bash -n "${ROOT}/tools/setup-temperature-exporter.sh"
assert_ok "the firewall rule for Grafana cannot undo a finished install" bash -c \
  "[[ \$(grep -n -- '-dport 3000 -log nolog' '$INSTALLER' | head -1 | cut -d: -f1) -gt \$(grep -n '^trap - ERR' '$INSTALLER' | tail -1 | cut -d: -f1) ]]"
assert_file_contains "the installer opens Grafana to the trusted CIDR" '-dport 3000 -log nolog' "$INSTALLER"
assert_file_contains "the installer's summary shows the Grafana login" 'install/setup-metrics.sh" login' "$INSTALLER"
assert_file_contains "upgrade-all shows it too" 'setup-metrics.sh login' "${ROOT}/tools/upgrade-all.sh"
assert_ok "and only after its summary, which is what gets logged" bash -c \
  '! sed -n "/^print_summary() {/,/^}/p" "$1" | grep -q grafana' _ "${ROOT}/tools/upgrade-all.sh"
assert_file_contains "the routing guide says how to see the login again" 'setup-metrics.sh login' "${ROOT}/ROUTING.md"
assert_ok "provisioned dashboard is valid JSON with all metric families" python3 - "$metrics_setup" <<'PY'
import json
import pathlib
import sys

source = pathlib.Path(sys.argv[1]).read_text(encoding="utf-8")
assert source.index("EnvironmentFile=/etc/grafana/osr.env") < source.index('apt-get install -y "grafana')
assert source.index("systemctl mask prometheus.service") < source.index("apt-get install -y --no-install-recommends ca-certificates wget prometheus")
marker = "cat > \"${FS}/etc/grafana/osr-dashboards/router.json\" <<'EOF'\n"
dashboard = json.loads(source.split(marker, 1)[1].split("\nEOF", 1)[0])
expressions = "\n".join(target["expr"] for panel in dashboard["panels"]
                   for target in panel["targets"])
for name in ("osr_requests_total", "osr_upstream_failures_total",
             "osr_response_start_seconds_bucket", "osr_request_duration_seconds_bucket",
             "osr_in_flight_requests", "osr_server_up", "osr_server_models",
             "osr_inventory_age_seconds", "osr_remembered_conversations",
             "osr_cpu_temperature_celsius", "osr_gpu_temperature_celsius"):
    assert name in expressions, name
assert dashboard["uid"] == "osr-router"
assert len({panel["id"] for panel in dashboard["panels"]}) == len(dashboard["panels"])
assert all(0 <= panel["gridPos"]["x"] < 24 and
           panel["gridPos"]["x"] + panel["gridPos"]["w"] <= 24
           for panel in dashboard["panels"])
assert sum(panel["type"] == "stat" for panel in dashboard["panels"]) >= 4
assert 'up{job="osr"}' in expressions
assert 'status=~"5.."' in expressions
for name in ("osr_response_start_seconds_bucket", "osr_request_duration_seconds_bucket"):
    quantiles = [target["expr"] for panel in dashboard["panels"]
                 for target in panel["targets"] if name in target["expr"]]
    assert any(expr.startswith("histogram_quantile(0.5,") for expr in quantiles)
    assert any(expr.startswith("histogram_quantile(0.95,") for expr in quantiles)
PY

describe new_names_only
# A new install uses only the osr-* names: the units, their account, and the
# defaults for the Gitea router account and the Mattermost team, channel and
# posting name. Old names appear only where an existing install is migrated
# or recognised.
for unit in "$ROOT"/services/*/*.service; do
  if grep -E '^(User|Group)=' "$unit" | grep -qv '=osr-router$'; then
    assert_fail "${unit#"$ROOT"/} runs as osr-router" true
  else
    assert_ok "${unit#"$ROOT"/} runs as osr-router" true
  fi
done
inst="$ROOT/open-smart-router-install.sh"
assert_ok   "the installer creates the osr-router account" grep -q 'useradd --system --gid osr-router .* osr-router$' "$inst"
assert_fail "and no ollama-router account" grep -Eq '(useradd|groupadd).*ollama-router' "$inst"
assert_ok   "router.env posts as OSRMonitor" grep -qx 'MATTERMOST_MONITOR_USER=OSRMonitor' "$ROOT/env/router.env"
assert_ok   "to osr-monitor" grep -qx 'MATTERMOST_CHANNEL=osr-monitor' "$ROOT/env/router.env"
assert_ok   "the installer's channel default is osr-monitor" grep -q 'MATTERMOST_CHANNEL="${MATTERMOST_CHANNEL:-osr-monitor}"' "$inst"
assert_ok   "Gitea's router account default is osr-router" grep -q 'GITEA_ROUTER_USER=${GITEA_ROUTER_USER:-osr-router}' "$ROOT/targets/gitea/install-target.sh"
assert_ok   "Mattermost's team default is osr" grep -q 'default_team=osr default_channel=osr-monitor' "$ROOT/targets/mattermost/install-target.sh"
# Every other mention of an old name sits beside the migration or recognition
# code it belongs to: a line naming the old and the new name, or a comment
# saying it is from before the rename.
stray=$(cd "$ROOT" && git grep -n -E 'ollama-(router|monitor)|OllamaMonitor' -- \
          'services' 'install' 'env' 'targets/*/install-target.sh' 'targets/*/provision-lxc.sh' 'tools' 'open-smart-router-install.sh' 2>/dev/null |
        grep -viE 'osr-(router|monitor)|before (the|it was) renam|pre-rename|legacy|recorded|default_team=ollama')
assert_eq "no old name outside migration code" "" "$stray"

describe llama_cpu_flags
# The targets that build llama.cpp for a local embedding model name the
# instruction sets, and never one that an older node lacks. With "sed | head" a CPU with many cores broke the pipe, the
# list came back empty, and llama.cpp was silently built for the native CPU.
cores=$(mktemp)
awk 'BEGIN { for (i = 0; i < 20000; i++) print "flags\t\t: fpu avx f16c avx2 fma bmi2" }' > "$cores"
for t in agentic-memora honcho mem0 memora rag-mcp; do
  fn=$(awk '/^cpu_flags\(\)/ { c = 1 } c { print } c && /^}/ { exit }' "$ROOT/targets/$t/install-target.sh")
  # shellcheck disable=SC2016  # expanded by the inner shell
  got=$(bash -c 'set -Eeuo pipefail; cpuinfo=$1; eval "$2"; mapfile -t f < <(cpu_flags); echo "${f[*]-}"' _ "$cores" "$fn" 2>&1)
  assert_eq "$t builds for older CPUs on a new one with many cores" \
    '-DGGML_NATIVE=OFF -DGGML_AVX=ON -DGGML_F16C=ON -DGGML_FMA=OFF -DGGML_AVX2=OFF -DGGML_BMI2=OFF' "$got"
done
rm -f -- "$cores"

summary
