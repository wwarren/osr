#!/usr/bin/env bash
# Resolve speculative decoding from the GGUF at each service start. A model
# may have been staged after install, or replaced at the same path.
set -Eeuo pipefail
source "$(dirname -- "${BASH_SOURCE[0]}")/speculative.sh"

LLAMA_MTP=${LLAMA_MTP:-off}
LLAMA_DRAFTER=${LLAMA_DRAFTER:-auto}
LLAMA_DRAFT_MODEL=${LLAMA_DRAFT_MODEL:-}
spec=$(llama_spec_args) || exit 1
spec_args=() extra_args=()
read -r -a spec_args <<< "$spec"
read -r -a extra_args <<< "${LLAMA_EXTRA_ARGS:-}"

exec "${LLAMA_SERVER_BIN:-/opt/llama-target/bin/llama-server}" \
    --host 127.0.0.1 --port 8081 --model "$MODEL_PATH" --alias "$MODEL_ALIAS" \
    --ctx-size "$CONTEXT_SIZE" --parallel "$PARALLEL_SLOTS" --threads "$THREADS" \
    --n-gpu-layers "$GPU_LAYERS" --jinja --metrics --slots \
    "${spec_args[@]}" "${extra_args[@]}"
