#!/usr/bin/env bash
# Official Qwen3.8-Flash-Next Basalt packs. Sizes are tenths of GiB from the
# model card; the third column is the routed expert set, not total RAM use.
# Keep rows in increasing quality order for the recommendation below.
basalt_model_rows() {
    cat <<'PACKS'
UD-IQ1_S|656|311
UD-IQ1_M|671|324
UD-IQ2_XS|744|394
UD-IQ3_XXS|816|468
UD-IQ4_XS|909|562
NVFP4-DQ6_K|1220|633
NVFP4-DQ8|1233|633
UD-Q4_K_XL|1067|717
UD-Q5_K_XL|1505|916
UD-Q6_K_XL|1606|1017
Q8_0|1783|1195
PACKS
}

basalt_model_file() { printf 'Qwen3.8-FN-%s.basalt\n' "$1"; }

basalt_model_choice() {
    local suffix file experts
    while IFS='|' read -r suffix file experts; do
        [[ $1 == "$suffix" || $1 == "$(basalt_model_file "$suffix")" ]] && return 0
    done < <(basalt_model_rows)
    return 1
}

basalt_model_menu() {
    local suffix file experts
    while IFS='|' read -r suffix file experts; do
        printf '  %-15s %5d.%d GiB file, %5d.%d GiB experts\n' \
            "$suffix" "$((file / 10))" "$((file % 10))" \
            "$((experts / 10))" "$((experts % 10))"
    done < <(basalt_model_rows)
}

basalt_gpu_vram_mib() {
    command -v nvidia-smi >/dev/null 2>&1 || return 0
    local index value total=0
    local -a indices
    IFS=, read -r -a indices <<< "$1"
    for index in "${indices[@]}"; do
        value=$(nvidia-smi -i "$index" --query-gpu=memory.total --format=csv,noheader,nounits 2>/dev/null) || return 0
        value=${value//[[:space:]]/}
        [[ $value =~ ^[0-9]+$ ]] || return 0
        total=$((total + value))
    done
    (( total > 0 )) && printf '%s\n' "$total"
    return 0
}

basalt_host_available_mib() {
    [[ -r /proc/meminfo ]] || return 0
    awk '/^MemAvailable:/ { printf "%d\n", $2 / 1024; exit }' /proc/meminfo
}

# Recommend the highest-quality pack that fits a conservative resident-expert
# budget: experts plus 16 GiB for the server, host buffers and context, and a
# disk budget of file size plus 30 GiB for the OS, CUDA, source and build.
# GPU tiers limit the suggestion for smaller cards; they are performance
# guidance, not a claim that larger packs cannot run. Empty means none fits.
basalt_model_recommendation() {
    local vram=${1:-} host_ram=${2:-} ct_ram=$3 disk_gb=$4
    local max_tier=11 tier=0 suffix file experts chosen=''
    if [[ ! $vram =~ ^[0-9]+$ ]]; then max_tier=4
    elif (( vram < 12000 )); then max_tier=2
    elif (( vram < 16000 )); then max_tier=3
    elif (( vram < 24000 )); then max_tier=4
    elif (( vram < 32000 )); then max_tier=5
    elif (( vram < 48000 )); then max_tier=8
    fi
    while IFS='|' read -r suffix file experts; do
        tier=$((tier + 1))
        (( tier <= max_tier )) || continue
        # Values are in tenths of GiB; compare in MiB to avoid rounding down.
        (( file * 1024 + 300 * 1024 <= disk_gb * 10240 )) || continue
        (( experts * 1024 + 160 * 1024 <= ct_ram * 10 )) || continue
        if [[ $host_ram =~ ^[0-9]+$ ]]; then
            (( experts * 1024 + 160 * 1024 <= host_ram * 10 )) || continue
        fi
        chosen=$suffix
    done < <(basalt_model_rows)
    [[ -z $chosen ]] || printf '%s\n' "$chosen"
}

# basalt_model_experts_mib MODEL: the routed expert set (MiB) of a listed pack,
# by suffix or file name; nothing for another model.
basalt_model_experts_mib() {
    local suffix file experts
    while IFS='|' read -r suffix file experts; do
        if [[ $1 == "$suffix" || $1 == "$(basalt_model_file "$suffix")" ]]; then
            printf '%s\n' "$(( (experts * 1024 + 9) / 10 ))"
            return 0
        fi
    done < <(basalt_model_rows)
}

# The pack's architecture and what Basalt takes for it; install-target.sh holds
# an identical copy (test-provision.sh checks it).
# BEGIN shared pack architecture
# basalt_pack_arch MODEL: the Basalt architecture id an official pack needs in
# the engine, from its file name; nothing for a name this script does not know.
basalt_pack_arch() {
    case $1 in
        Qwen3.8-FN-*|Qwen4-35B-A3B*|Swift-Qwen4-35B-A3B*) echo qwen4exp ;;
        DeepSeek-V4.1-Flash*) echo deepseek41 ;;
        Hy4-flash*) echo hy4flash ;;
        Gemma-4-*) echo gemma4 ;;
        Inkling-2-Mini*) echo inkling2 ;;
        Mistral-5-Nano*) echo mistral5 ;;
        GLM5.3-Flash*|GLM-5.3-Flash*) echo glm5next ;;
    esac
}

# basalt_arch_limits ARCH: what Basalt's model table (2026-12-12; Inkling 2 Mini
# and Mistral 5 Nano 2027-01-02) gives ARCH, as KV formats|KV streaming|several
# requests|most context tokens (empty: the installer's own limit). DeepSeek's and
# Mistral 5's --kv default is fp8, which BASALT_KV=fp16 keeps by passing no --kv;
# GLM-5.3-Flash runs one sequence (no --max-running). Mistral 5 streams only as
# --kv-resident host, not the cell count BASALT_KV_RESIDENT gives.
basalt_arch_limits() {
    case $1 in
        qwen4exp) echo 'fp16 int8 nvfp4 k8v4 k8v5|yes|yes|' ;;
        deepseek41) echo 'fp16 fp8|no|yes|' ;;
        hy4flash) echo 'fp16 fp8|no|yes|' ;;
        gemma4) echo 'fp16 fp8|no|yes|262144' ;;
        inkling2) echo 'fp16 fp8 int8 nvfp4|no|yes|' ;;
        mistral5) echo 'fp16 fp8 int8|no|yes|' ;;
        glm5next) echo 'fp16|no|no|' ;;
    esac
}

# basalt_settings_problem MODEL: why the BASALT_* settings do not suit MODEL's
# architecture, as one line; nothing when they do or MODEL is not recognised.
basalt_settings_problem() {
    local arch kv stream slots most
    arch=$(basalt_pack_arch "$1")
    [[ -n $arch ]] || return 0
    if [[ $BASALT_BUILD_MODELS != all && ";$BASALT_BUILD_MODELS;" != *";$arch;"* ]]; then
        echo "$1 needs the $arch architecture: add it to BASALT_BUILD_MODELS (e.g. BASALT_BUILD_MODELS=${BASALT_BUILD_MODELS//;/,},$arch)."
        return 0
    fi
    IFS='|' read -r kv stream slots most <<< "$(basalt_arch_limits "$arch")"
    if [[ $BASALT_KV == q4_0 && $arch == qwen4exp ]]; then
        # Basalt removed its q4_0 KV cache on 2026-12-12 (nvfp4 replaced it).
        echo "Basalt no longer has a q4_0 KV cache (removed 2026-12-12): set BASALT_KV=nvfp4, which takes the same memory, or one of ${kv// /, }."
    elif [[ " $kv " != *" $BASALT_KV "* ]]; then
        echo "$1 takes no BASALT_KV=$BASALT_KV: use ${kv// / or }$( [[ $arch != deepseek41 && $arch != mistral5 ]] || printf ' (fp16 passes no --kv, which keeps its own fp8 cache)' )."
    elif [[ $stream == no ]] && (( BASALT_KV_RESIDENT > 0 )); then
        echo "$1 does not stream its KV cache: set BASALT_KV_RESIDENT=0."
    elif [[ $slots == no ]] && (( BASALT_PARALLEL != 1 )); then
        echo "$1 runs one request at a time: set BASALT_PARALLEL=1."
    elif [[ -n $most ]] && (( BASALT_CONTEXT > most )); then
        echo "$1 takes at most $most context tokens: lower BASALT_CONTEXT."
    elif [[ ${BASALT_DRAFTER:-auto} != auto && $arch != qwen4exp ]]; then
        # Only Qwen4 (qwen4exp) packs can hold several drafters (--drafter).
        echo "$1 drafts with its pack's own drafter only: set BASALT_DRAFTER=auto (BASALT_MTP=off drafts nothing)."
    fi
}

# basalt_gpu_mode: the --gpu-mode two or more cards start with; nothing for one
# card, which takes none. Basalt (0.5.7 on) refuses several cards without a mode
# and never picks one; auto is peer, its replacement for the old automatic use
# of a second card.
basalt_gpu_mode() {
    [[ $BASALT_GPUS == *,* ]] || return 0
    if [[ $BASALT_GPU_MODE == auto ]]; then echo peer; else echo "$BASALT_GPU_MODE"; fi
}

# basalt_arch_modes ARCH: the GPU modes ARCH takes and the most cards of each
# (upstream's docs/configuration/gpus.md, 2027-01-02); nothing when it runs on
# one card only. Of qwen4exp, only Qwen4-35B-A3B takes tensor.
basalt_arch_modes() {
    case $1 in
        qwen4exp) echo 'peer:4 split:8 tensor:2' ;;
        deepseek41) echo 'peer:9 split:2' ;;
        hy4flash) echo 'peer:4 split:2' ;;
        inkling2) echo 'peer:2 split:2' ;;
        mistral5) echo 'peer:6 tensor:2' ;;
        glm5next) echo 'peer:2' ;;
    esac
}

# basalt_gpu_mode_problem MODEL: why the cards and GPU mode do not suit MODEL,
# as one line; nothing when they do. Not part of basalt_settings_problem, which
# also judges saved records: an old record must still load so it can be changed.
basalt_gpu_mode_problem() {
    local arch mode modes entry most='' names='' cards
    mode=$(basalt_gpu_mode)
    if [[ -z $mode ]]; then
        [[ $BASALT_GPU_MODE == auto ]] ||
            echo "BASALT_GPU_MODE=$BASALT_GPU_MODE needs two or more cards in BASALT_GPUS: add a card, or set BASALT_GPU_MODE=auto."
        return 0
    fi
    cards=${BASALT_GPUS//[^,]/}
    cards=$(( ${#cards} + 1 ))
    if [[ $mode == tensor ]] && (( cards != 2 )); then
        echo "BASALT_GPU_MODE=tensor takes two cards, not $cards: change BASALT_GPUS."
        return 0
    fi
    arch=$(basalt_pack_arch "$1")
    [[ -n $arch ]] || return 0
    modes=$(basalt_arch_modes "$arch")
    [[ $arch != qwen4exp || $1 == *Qwen4-35B-A3B* ]] || modes=${modes% tensor:2}
    if [[ -z $modes ]]; then
        echo "$1 runs on one GPU: set BASALT_GPUS to a single card."
        return 0
    fi
    for entry in $modes; do
        names+="${names:+ or }${entry%:*}"
        [[ ${entry%:*} != "$mode" ]] || most=${entry#*:}
    done
    if [[ -z $most ]]; then
        echo "$1 takes no BASALT_GPU_MODE=$mode: use $names."
    elif (( cards > most )); then
        echo "$1 takes at most $most cards with BASALT_GPU_MODE=$mode: list fewer in BASALT_GPUS."
    elif [[ $arch == mistral5 && $mode == tensor ]] && (( BASALT_PARALLEL != 1 )); then
        echo "$1 runs one request at a time with BASALT_GPU_MODE=tensor: set BASALT_PARALLEL=1."
    elif [[ $mode != peer && ${BASALT_DRAFTER:-auto} == dmtp ]]; then
        echo "BASALT_DRAFTER=dmtp does not run with BASALT_GPU_MODE=$mode: use peer, or another drafter."
    fi
}
# END shared pack architecture

# basalt_pack_file_gib MODEL: the pack file's size in GiB, rounded up, for a
# listed Flash-Next pack or a published pack of another model (Hugging Face
# sizes: DeepSeek UD-IQ1_M 260 GB, UD-IQ2_XXS 285 GB, NVFP4 428 GB, the
# community STQ packs 254.1 and 278.7 GiB; Hy4-flash-NVFP4 158.7 GB; Gemma 4
# 26B A4B 18.4 GB, 31B 26.1 GB, 12B 14.4 GB; Inkling-2-Mini-NVFP4-MX8 19.6 GB;
# Mistral-5-Nano-Preview-MXFP4 59.2 GB; GLM-5.3-Flash, built locally:
# UD-IQ1_S 93.3 GB as its GGUF, NVFP4 170.1 GiB); nothing for another file.
basalt_pack_file_gib() {
    local suffix file experts
    case $1 in
        DeepSeek-V4.1-Flash-1017-UD-IQ1_M.basalt) echo 243; return 0 ;;
        DeepSeek-V4.1-Flash-1017-UD-IQ2_XXS.basalt) echo 266; return 0 ;;
        DeepSeek-V4.1-Flash-1017-NVFP4.basalt) echo 399; return 0 ;;
        DeepSeek-V4.1-Flash-1017-STQ-1.75bpw-Q8Trunk.basalt) echo 255; return 0 ;;
        DeepSeek-V4.1-Flash-1017-STQ-FullLoopCoda.basalt) echo 279; return 0 ;;
        Swift-Qwen4-35B-A3B-NVFP4.basalt) echo 33; return 0 ;;
        Swift-Qwen4-35B-A3B-MXFP8.basalt) echo 58; return 0 ;;
        Hy4-flash-NVFP4.basalt) echo 148; return 0 ;;
        Gemma-4-26B-A4B-it-NVFP4-F8.basalt) echo 18; return 0 ;;
        Gemma-4-31B-it-NVFP4-F8.basalt) echo 25; return 0 ;;
        Gemma-4-12B-it-F8.basalt) echo 14; return 0 ;;
        Inkling-2-Mini-NVFP4-MX8.basalt) echo 19; return 0 ;;
        Mistral-5-Nano-Preview-MXFP4.basalt) echo 56; return 0 ;;
        GLM-5.3-Flash-NVFP4.basalt) echo 171; return 0 ;;
        GLM5.3-Flash-UD-IQ1_S.basalt) echo 87; return 0 ;;
    esac
    while IFS='|' read -r suffix file experts; do
        if [[ $1 == "$suffix" || $1 == "$(basalt_model_file "$suffix")" ]]; then
            printf '%s\n' "$(( (file + 9) / 10 ))"
            return 0
        fi
    done < <(basalt_model_rows)
}

# --- Streamed KV cache RAM ----------------------------------------------------
# install-target.sh carries identical copies of the functions below, so a run
# inside the CT warns the same way; test-provision.sh checks that they match.
# BEGIN shared KV RAM estimate
# basalt_kv_cell_bytes KV: bytes per context cell in the pinned RAM copy of a
# streamed cache: 12 QSA layers and the MTP drafter's, each 2 KV heads of 256
# dims (upstream qsa_real_shapes and kv_block_bytes): fp16 2048, int8 1056,
# k8v5 928 (Q8_0 keys and Q5_1 values) and nvfp4 576 (E2M1 codes with an E4M3
# scale per 16 values, stored as the former q4_0 blocks). k8v4 does not stream.
basalt_kv_cell_bytes() {
    case $1 in
        fp16) echo $((13 * 2048)) ;;
        int8) echo $((13 * 1056)) ;;
        k8v5) echo $((13 * 928)) ;;
        nvfp4) echo $((13 * 576)) ;;
        *) echo 0 ;;
    esac
}

# basalt_kv_host_mib CONTEXT KV RESIDENT: MiB of RAM Basalt pins for a streamed
# KV cache, or 0 when the whole cache stays in VRAM. The RAM copy holds every
# cell of the context, not only those past RESIDENT, in pages of 4 cells.
basalt_kv_host_mib() {
    local pages=$(( ($1 + 3) / 4 )) resident_pages=$(( ($3 + 3) / 4 ))
    if (( $3 <= 0 || resident_pages >= pages )); then echo 0; return 0; fi
    echo $(( (pages * 4 * $(basalt_kv_cell_bytes "$2") + 1048575) / 1048576 ))
}

# basalt_gib MIB: MIB as GiB with one decimal.
basalt_gib() { printf '%d.%d' $(( $1 / 1024 )) $(( $1 % 1024 * 10 / 1024 )); }

# basalt_kv_ram_warning KV_MIB EXPERTS_MIB LIMIT_MIB LIMIT: a warning line when
# the pinned KV cache, the pack's routed experts (EXPERTS_MIB; empty when not
# known) and 16 GiB for the server, buffers and checkpoints exceed LIMIT_MIB,
# described as LIMIT. Nothing when it fits, nothing streams or LIMIT_MIB is not
# known. The budget is the model recommendation's, so it is conservative:
# Basalt can keep some experts in VRAM, but the pinned cache cannot move.
basalt_kv_ram_warning() {
    local kv=$1 experts=$2 limit=$3 what=$4 need with
    [[ $kv =~ ^[0-9]+$ && $limit =~ ^[0-9]+$ ]] && (( kv > 0 )) || return 0
    need=$(( kv + ${experts:-0} + 16384 ))
    (( need > limit )) || return 0
    if [[ -n $experts ]]; then
        with="the pack's $(basalt_gib "$experts") GiB of routed experts and 16 GiB for the server"
    else
        with="16 GiB for the server (and the routed experts of this pack, whose size is not known)"
    fi
    printf 'Warning: the streamed KV cache pins about %s GiB of RAM; with %s that is about %s GiB, more than %s (%s GiB). Basalt may fail to pin the cache or start with fewer experts in RAM. Add RAM, lower BASALT_CONTEXT, choose a smaller BASALT_KV (int8 is half of fp16, nvfp4 about half of int8), or set BASALT_KV_RESIDENT=0 to keep the cache in VRAM.\n' \
        "$(basalt_gib "$kv")" "$with" "$(basalt_gib "$need")" "$what" "$(basalt_gib "$limit")"
}
# END shared KV RAM estimate
