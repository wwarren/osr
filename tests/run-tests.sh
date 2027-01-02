#!/usr/bin/env bash
# Run every test suite (installer, manager, repo consistency, every
# targets/*/test-*.sh, and the router, monitor, bridge and integration Python
# tests) and report per-function coverage for the two main scripts.
#
#   bash tests/run-tests.sh              # run everything
#   bash tests/run-tests.sh installer    # run one suite
#   bash tests/run-tests.sh --coverage   # coverage report only, no tests
#   bash tests/run-tests.sh --list       # list suites
#   bash tests/run-tests.sh --strict     # also fail if any cases were skipped
#
# Exit status is non-zero if any suite fails OR any function is untested, so
# this can be wired straight into CI. Suites skip cases they cannot run here
# (most end-to-end cases need root); the result lists them. With --strict, or
# when CI=true, a skip fails the run, so CI cannot pass without running them.
#
# Suites run without stdin or a terminal, so an unfed prompt fails instead of
# blocking. One that runs longer than SUITE_TIMEOUT seconds (default 1800) is
# stopped and fails; the run goes on with the next suite.

set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "${HERE}/.." && pwd)"
EXTRACT="${HERE}/lib/extract-functions.py"
SKIP_PARSER="${HERE}/lib/parse-skips.py"
RUN_SUITE="${HERE}/lib/run-suite.py"
SUITE_TIMEOUT="${SUITE_TIMEOUT:-1800}"

# suite-name : script-under-test : test-file
SUITES=(
  "installer:${ROOT}/open-smart-router-install.sh:${HERE}/test-installer.sh"
  "manage:${ROOT}/install/manage-model-servers.sh:${HERE}/test-manage.sh"
)
# Suites without per-function coverage: repo consistency, the inference-target
# scripts, the services' Python tests and the runner's own tests. Each suite is
# one record, so its name, kind, interpreter and file cannot drift apart:
#
#   add_suite NAME shell  SCRIPT          bash SCRIPT
#   add_suite NAME pytest FILE PYTHON     PYTHON -m pytest -q FILE
#   add_suite NAME python FILE PYTHON     PYTHON FILE (standard-library unittest)
EXTRA_NAMES=(); EXTRA_KINDS=(); EXTRA_PATHS=(); EXTRA_PYTHONS=()
add_suite() {
  local name=$1 kind=$2 path=$3 python=${4:-}
  case "$kind" in
    shell) [[ -z "$python" ]] || { echo "add_suite ${name}: a shell suite takes no interpreter" >&2; exit 2; } ;;
    pytest|python) [[ -n "$python" ]] || { echo "add_suite ${name}: ${kind} needs an interpreter" >&2; exit 2; } ;;
    *) echo "add_suite ${name}: unknown suite kind '${kind}'" >&2; exit 2 ;;
  esac
  [[ -n "$path" ]] || { echo "add_suite ${name}: no test file" >&2; exit 2; }
  EXTRA_NAMES+=("$name"); EXTRA_KINDS+=("$kind"); EXTRA_PATHS+=("$path"); EXTRA_PYTHONS+=("$python")
}
add_suite repo          shell "${HERE}/test-repo.sh"
add_suite cloud-config  shell "${HERE}/test-cloud-config.sh"
add_suite metrics-setup shell "${HERE}/test-metrics-setup.sh"
add_suite nvidia        shell "${HERE}/test-nvidia.sh"
add_suite host-gpu      shell "${HERE}/test-host-gpu.sh"
add_suite gpu-drivers   shell "${HERE}/test-gpu-drivers.sh"
add_suite update        shell "${HERE}/test-update.sh"
add_suite remote-update shell "${HERE}/test-remote-update.sh"
add_suite upgrade-all   shell "${HERE}/test-upgrade-all.sh"
add_suite pct-cluster   shell "${HERE}/test-pct-cluster.sh"
add_suite cluster-tools shell "${HERE}/test-cluster-tools.sh"
add_suite target-cwd    shell "${HERE}/test-target-cwd.sh"
add_suite cluster-ssh   shell "${HERE}/test-setup-cluster-ssh.sh"
add_suite mattermost    shell "${HERE}/test-mattermost.sh"
add_suite gitea         shell "${HERE}/test-gitea.sh"
add_suite runner-skips  shell "${HERE}/test-runner-skips.sh"
for _t in "${ROOT}"/targets/*/test-*.sh; do
  [[ -f "$_t" ]] || continue
  _target=$(basename "$(dirname "$_t")")
  add_suite "${_target}-$(basename "$_t" .sh | sed 's/^test-//')" shell "$_t"
done
add_suite pve-select shell "${ROOT}/targets/test-pve-select.sh"
add_suite pve-firewall-swap shell "${ROOT}/targets/test-pve-firewall-swap.sh"
add_suite signal-rollback shell "${HERE}/test-signal-rollback.sh"
add_suite nvidia-lxc shell "${ROOT}/targets/test-nvidia-lxc.sh"
# The router and the llama.cpp bridge pin different fastapi versions, so each
# pytest suite can run under its own interpreter (CI builds one venv per
# service from its requirements.txt). Both default to python3. The AirLLM
# server tests stub airllm/torch and only need the bridge's fastapi stack.
ROUTER_PYTHON="${ROUTER_PYTHON:-python3}"
BRIDGE_PYTHON="${BRIDGE_PYTHON:-python3}"
# The pinned LiteLLM (services/litellm-proxy/requirements.lock), for the Kindi
# retry test. Without it that suite prints a SKIP line, which --strict fails.
LITELLM_PYTHON="${LITELLM_PYTHON:-python3}"
add_suite bridge  pytest "${ROOT}/targets/llamacpp/test_bridge.py" "$BRIDGE_PYTHON"
# The llama.cpp monitor dashboard runs on the bridge's venv.
add_suite llamacpp-dashboard pytest "${ROOT}/targets/llamacpp/test_dashboard.py" "$BRIDGE_PYTHON"
add_suite airllm  pytest "${ROOT}/targets/airllm/test_server.py"   "$BRIDGE_PYTHON"
add_suite router  pytest "${HERE}/test_router.py"                  "$ROUTER_PYTHON"
add_suite subagent-spread pytest "${HERE}/test_subagent_spread.py"  "$ROUTER_PYTHON"
add_suite monitor pytest "${HERE}/test_monitor.py"                 "$ROUTER_PYTHON"
add_suite temperature-exporter python "${HERE}/test_temperature_exporter.py" python3
# Standard-library unittest scripts: no venv needed.
add_suite open-terminal-integration python "${ROOT}/targets/open-terminal/test-integration.py" python3
# The workspace gateway runs from the Open Terminal venv (starlette, httpx,
# websockets, uvicorn from targets/open-terminal/requirements.lock). Without
# OPEN_TERMINAL_PYTHON that suite prints a SKIP line, which --strict fails.
OPEN_TERMINAL_PYTHON="${OPEN_TERMINAL_PYTHON:-python3}"
add_suite open-terminal-gateway     python "${ROOT}/targets/open-terminal/test-gateway.py"     "$OPEN_TERMINAL_PYTHON"
add_suite open-terminal-webui-probe python "${ROOT}/targets/open-terminal/test-webui-probe.py" python3
add_suite hermes-integration        python "${ROOT}/targets/hermes/test-integration.py"        python3
add_suite hermes-direct-dispatch    python "${ROOT}/targets/hermes/test-direct-dispatch.py"    python3
add_suite openclaw-integration      python "${ROOT}/targets/openclaw/test-integration.py"      python3
add_suite opencode-integration      python "${ROOT}/targets/opencode/test-integration.py"      python3
add_suite opencode-openai-proxy     python "${ROOT}/targets/opencode/test-openai-proxy.py"     python3
add_suite pithagoras-integration    python "${ROOT}/targets/pithagoras/test-integration.py"    python3
add_suite pithagoras-openai-proxy   python "${ROOT}/targets/pithagoras/test-openai-proxy.py"   python3
add_suite vibe-integration          python "${ROOT}/targets/vibe/test-integration.py"          python3
add_suite vibe-openai-proxy         python "${ROOT}/targets/vibe/test-openai-proxy.py"         python3
add_suite deepseek-harness-integration  python "${ROOT}/targets/deepseek-harness/test-integration.py"  python3
add_suite deepseek-harness-openai-proxy python "${ROOT}/targets/deepseek-harness/test-openai-proxy.py" python3
add_suite comfyui-integration       python "${ROOT}/targets/comfyui/test-integration.py"       python3
add_suite webui-images              python "${HERE}/test-webui-images.py"                      python3
add_suite webui-model-tools         python "${HERE}/test-webui-model-tools.py"                 python3
add_suite honcho-integration        python "${ROOT}/targets/honcho/test-integrate.py"          python3
add_suite honcho-gateway            python "${ROOT}/targets/honcho/test-gateway.py"            python3
add_suite honcho-budgets            python "${ROOT}/targets/honcho/test-budgets.py"            python3
add_suite honcho-proxy              python "${ROOT}/targets/honcho/test-proxy.py"              python3
add_suite honcho-model-choices      python "${ROOT}/targets/honcho/test-model-choices.py"      python3
add_suite rag-mcp-integration       python "${ROOT}/targets/rag-mcp/test-integration.py"       python3
add_suite rag-mcp-agent-connection  python "${ROOT}/targets/rag-mcp/test-connect-agent.py"      python3
add_suite honcho-connector          shell "${ROOT}/targets/honcho/test-connect-agent.sh"
add_suite rag-mcp-upload-command   python "${ROOT}/targets/rag-mcp/test-upload.py"            python3
add_suite rag-mcp-connector         shell "${ROOT}/targets/rag-mcp/test-connect-agent.sh"
add_suite rag-mcp-save-button       python "${ROOT}/targets/rag-mcp/test-webui-action.py"    python3
add_suite mem0-integration          python "${ROOT}/targets/mem0/test-integrate.py"            python3
add_suite mem0-gateway              python "${ROOT}/targets/mem0/test-gateway.py"              python3
add_suite mem0-proxy                python "${ROOT}/targets/mem0/test-proxy.py"                python3
add_suite mem0-agent-connection     python "${ROOT}/targets/mem0/test-connect-agent.py"        python3
add_suite mem0-connector            shell "${ROOT}/targets/mem0/test-connect-agent.sh"
add_suite agentic-memora-integration python "${ROOT}/targets/agentic-memora/test-integrate.py" python3
add_suite agentic-memora-gateway    python "${ROOT}/targets/agentic-memora/test-gateway.py"    python3
add_suite agentic-memora-proxy      python "${ROOT}/targets/agentic-memora/test-proxy.py"      python3
add_suite agentic-memora-agent-connection python "${ROOT}/targets/agentic-memora/test-connect-agent.py" python3
add_suite agentic-memora-connector  shell "${ROOT}/targets/agentic-memora/test-connect-agent.sh"
# The RAG service against a real PostgreSQL with pgvector. It needs system
# packages the other suites do not, so it is registered only when RAG_PYTHON
# names its venv; CI runs it in a job of its own (rag-service).
[[ -z ${RAG_PYTHON:-} ]] || add_suite rag-service python "${ROOT}/tests/rag/test_rag.py" "$RAG_PYTHON"
add_suite memora-integration        python "${ROOT}/targets/memora/test-integration.py"        python3
add_suite memora-agent-connection   python "${ROOT}/targets/memora/test-connect-agent.py"      python3
add_suite memora-proxy              python "${ROOT}/targets/memora/test-proxy.py"              python3
# The Memora service against the pinned Memora commit, in the venv of its hash
# lock (MEMORA_PYTHON) and with Memora's source (MEMORA_SOURCE); CI runs it in a
# job of its own (memora-service).
[[ -z ${MEMORA_PYTHON:-} ]] || add_suite memora-service python "${ROOT}/tests/memora/test_memora.py" "$MEMORA_PYTHON"
add_suite hcom-integration          python "${ROOT}/targets/hcom/test-integration.py"          python3
add_suite skip-report               python "${HERE}/test-skip-report.py"                       python3
add_suite litellm-retries           python "${HERE}/test-litellm-retries.py"                   "$LITELLM_PYTHON"

c_red=$'\033[31m'; c_grn=$'\033[32m'; c_yel=$'\033[33m'; c_bld=$'\033[1m'; c_off=$'\033[0m'
[[ -t 1 ]] || { c_red=""; c_grn=""; c_yel=""; c_bld=""; c_off=""; }

want=""; coverage_only=false; list_only=false; strict=false
case "${CI:-}" in true|1) strict=true ;; esac
for arg in "$@"; do
  case "$arg" in
    --coverage) coverage_only=true ;;
    --list)     list_only=true ;;
    --strict)   strict=true ;;
    -h|--help)  awk 'NR > 1 && /^#/ { sub(/^# ?/, ""); print; next } NR > 1 { exit }' "${BASH_SOURCE[0]}"; exit 0 ;;
    -*)         echo "unknown option: $arg" >&2; exit 2 ;;
    *)          want="$arg" ;;
  esac
done

if $list_only; then
  for entry in "${SUITES[@]}"; do echo "${entry%%:*}"; done
  printf '%s\n' "${EXTRA_NAMES[@]}"
  exit 0
fi

command -v python3 >/dev/null || { echo "python3 is required" >&2; exit 1; }
[[ "$SUITE_TIMEOUT" =~ ^[1-9][0-9]{0,5}$ ]] || { echo "SUITE_TIMEOUT must be a whole number of seconds, 1 to 999999" >&2; exit 2; }

# ── coverage: which extracted functions have a `describe` block ───────────────
uncovered_total=0
coverage_report() {
  local name script test all cov missing count described
  printf '\n%s── coverage ──────────────────────────────────────%s\n' "$c_bld" "$c_off"
  for entry in "${SUITES[@]}"; do
    IFS=: read -r name script test <<< "$entry"
    [[ -n "$want" && "$want" != "$name" ]] && continue
    [[ -f "$script" && -f "$test" ]] || { printf '  %sskip%s %s (missing file)\n' "$c_yel" "$c_off" "$name"; continue; }

    all="$(python3 "$EXTRACT" "$script" --list | sort -u)"
    # `describe <name>` lines name the function under test.
    cov="$(grep -oE '^describe [a-z_][a-z0-9_]*' "$test" | awk '{print $2}' | sort -u)"
    missing="$(comm -23 <(printf '%s\n' "$all") <(printf '%s\n' "$cov"))"
    count="$(printf '%s\n' "$all" | grep -c . || true)"
    described="$(comm -12 <(printf '%s\n' "$all") <(printf '%s\n' "$cov") | grep -c . || true)"

    if [[ -z "$missing" ]]; then
      printf '  %s%3d/%-3d%s %s — every function has a test\n' \
        "$c_grn" "$described" "$count" "$c_off" "$name"
    else
      printf '  %s%3d/%-3d%s %s — untested:\n' "$c_red" "$described" "$count" "$c_off" "$name"
      printf '           %s\n' $missing
      uncovered_total=$(( uncovered_total + $(printf '%s\n' "$missing" | grep -c .) ))
    fi
  done
}

if $coverage_only; then
  coverage_report
  (( uncovered_total == 0 )) || exit 1
  exit 0
fi

# ── run the suites ────────────────────────────────────────────────────────────
failed_suites=()
skipped=()
ran_any=false
suite_out="$(mktemp "${TMPDIR:-/tmp}/run-tests.XXXXXX")"
trap 'rm -f -- "$suite_out"' EXIT

# run_suite NAME CMD...: show and capture every kind of suite so skip reports
# from shell, pytest and unittest all reach the strict-mode gate.
run_suite() {
  local name=$1 rc line reports
  shift
  python3 "$RUN_SUITE" "$SUITE_TIMEOUT" "$@" 2>&1 | tee "$suite_out"
  rc=${PIPESTATUS[0]}
  reports="$(python3 "$SKIP_PARSER" "$suite_out")" || return 1
  if [[ -n "$reports" ]]; then
    while IFS= read -r line; do
      skipped+=("${name}: ${line}")
    done <<< "$reports"
  fi
  return "$rc"
}
for entry in "${SUITES[@]}"; do
  IFS=: read -r name script test <<< "$entry"
  [[ -n "$want" && "$want" != "$name" ]] && continue
  ran_any=true
  if [[ ! -f "$test" ]]; then
    printf '%sMISSING%s suite file: %s\n' "$c_red" "$c_off" "$test"; failed_suites+=("$name"); continue
  fi
  if [[ ! -f "$script" ]]; then
    printf '%sMISSING%s script under test: %s\n' "$c_red" "$c_off" "$script"; failed_suites+=("$name"); continue
  fi
  printf '\n%s══ %s ══════════════════════════════════════════%s\n' "$c_bld" "$name" "$c_off"
  run_suite "$name" bash "$test" "$script" || failed_suites+=("$name")
done

for i in "${!EXTRA_NAMES[@]}"; do
  name="${EXTRA_NAMES[$i]}"
  [[ -n "$want" && "$want" != "$name" ]] && continue
  ran_any=true
  printf '\n%s══ %s ══════════════════════════════════════════%s\n' "$c_bld" "$name" "$c_off"
  case "${EXTRA_KINDS[$i]}" in
    shell)
      run_suite "$name" bash "${EXTRA_PATHS[$i]}" || failed_suites+=("$name")
      ;;
    pytest)
      if ! "${EXTRA_PYTHONS[$i]}" -c 'import pytest, fastapi, httpx' 2>/dev/null; then
        printf '  %sskip%s %s (needs: pip install pytest fastapi httpx)\n' "$c_yel" "$c_off" "$name"
        skipped+=("${name}: the whole suite (needs: pip install pytest fastapi httpx)")
        continue
      fi
      run_suite "$name" "${EXTRA_PYTHONS[$i]}" -m pytest -q "${EXTRA_PATHS[$i]}" || failed_suites+=("$name")
      ;;
    python)
      run_suite "$name" "${EXTRA_PYTHONS[$i]}" "${EXTRA_PATHS[$i]}" || failed_suites+=("$name")
      ;;
    *)
      printf 'ERROR: unknown suite type for %s\n' "$name" >&2
      failed_suites+=("$name")
      ;;
  esac
done

if ! $ran_any; then
  echo "no such suite: ${want}" >&2
  exit 2
fi

coverage_report

printf '\n%s══ result ═══════════════════════════════════════%s\n' "$c_bld" "$c_off"
rc=0
if (( ${#failed_suites[@]} > 0 )); then
  printf '%sFAILED suites:%s %s\n' "$c_red" "$c_off" "${failed_suites[*]}"
  rc=1
else
  printf '%sall suites passed%s\n' "$c_grn" "$c_off"
fi
if (( uncovered_total > 0 )); then
  printf '%s%d function(s) have no test%s\n' "$c_red" "$uncovered_total" "$c_off"
  rc=1
fi
if (( ${#skipped[@]} > 0 )); then
  if $strict; then
    printf '%sSKIPPED cases (not allowed with --strict or CI=true):%s\n' "$c_red" "$c_off"
    rc=1
  else
    printf '%sskipped cases (--strict fails on this):%s\n' "$c_yel" "$c_off"
  fi
  printf '  %s\n' "${skipped[@]}"
fi
exit $rc
