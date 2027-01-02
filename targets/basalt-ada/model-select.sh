#!/usr/bin/env bash
# The Basalt-Ada model menu: packs that suit an Ada Lovelace card (8 to 48 GB),
# from the fork's model guides (docs/models) and the Hugging Face file lists.
# One row per pack, in increasing quality:
#   key|file|Hugging Face repository|served alias|file size|routed experts|card
# Sizes are tenths of GiB. "routed experts" is the expert set Basalt keeps in
# VRAM or pinned RAM (0: the pack runs wholly on the card). "card" is the
# smallest card (GB) the pack is meant for: the STQ packs are cut for 8, 12 and
# 16 GB cards, the NVFP4 pack wants 20 GB or more, and Qwen3.6-35B-A3B keeps
# all 21.1 GiB on one card. basalt_card_mib turns it into the least memory
# nvidia-smi reports for such a card (an 8 GB RTX 4060 reports 8188 MiB).
basalt_model_rows() {
    cat <<'PACKS'
STQ-8GB|Qwen4-35B-A3B-STQ-2.500bpw-8GB.basalt|https://huggingface.co/florian862-art/Qwen4-35B-A3B-STQ-Basalt|qwen4-35b-a3b|247|95|8
STQ-12GB|Qwen4-35B-A3B-STQ-2.750bpw-12GB.basalt|https://huggingface.co/florian862-art/Qwen4-35B-A3B-STQ-Basalt|qwen4-35b-a3b|256|105|12
STQ-16GB|Qwen4-35B-A3B-STQ-3.000bpw-16GB.basalt|https://huggingface.co/florian862-art/Qwen4-35B-A3B-STQ-Basalt|qwen4-35b-a3b|266|114|16
NVFP4|Qwen4-35B-A3B-NVFP4.basalt|https://huggingface.co/jesdga/Qwen4-35B-A3B-Basalt|qwen4-35b-a3b|321|169|20
SWIFT-NVFP4|Swift-Qwen4-35B-A3B-NVFP4.basalt|https://huggingface.co/ukisai/Swift-Qwen4-35B-A3B-Basalt|swift-qwen4-35b-a3b|321|169|20
QWEN36-NVFP4|Qwen3.6-35B-A3B-NVFP4.basalt|https://huggingface.co/jesdga/Qwen3.6-35B-A3B-Basalt|qwen3.6-35b-a3b|211|0|24
PACKS
}

# basalt_model_row MODEL: the row of a listed pack, by key or file name.
basalt_model_row() {
    local key file rest
    while IFS='|' read -r key file rest; do
        if [[ $1 == "$key" || $1 == "$file" ]]; then printf '%s|%s|%s\n' "$key" "$file" "$rest"; return 0; fi
    done < <(basalt_model_rows)
    return 1
}
basalt_model_choice() { basalt_model_row "$1" >/dev/null; }
# basalt_model_field MODEL N: column N (1-7) of a listed pack's row.
basalt_model_field() {
    local row
    row=$(basalt_model_row "$1") || return 1
    cut -d'|' -f"$2" <<< "$row"
}
basalt_model_file() { basalt_model_field "$1" 2; }
basalt_model_repo() { basalt_model_field "$1" 3; }
basalt_model_alias() { basalt_model_field "$1" 4; }

basalt_card_mib() { echo $(( $1 * 1024 - 1200 )); }

basalt_model_menu() {
    local key file size experts card where
    while IFS='|' read -r key file _ _ size experts card; do
        if (( experts == 0 )); then where='all on the card'; else where="$((experts / 10)).$((experts % 10)) GiB experts"; fi
        printf '  %-13s %3d.%d GiB file, %-18s %2d GB+ card  %s\n' \
            "$key" "$((size / 10))" "$((size % 10))" "$where," "$card" "$file"
    done < <(basalt_model_rows)
}

# --- The host's NVIDIA cards ---------------------------------------------------
# BASALT_ADA_GPUS and GPU_DEVICES name cards by their host device number
# (/dev/nvidia<N>). The driver records each card's number in
# <BASALT_NVIDIA_PROC>/gpus/<PCI address>/information; nvidia-smi is asked by
# PCI address, never by its own index, which need not match that number.
BASALT_NVIDIA_PROC=${BASALT_NVIDIA_PROC:-/proc/driver/nvidia}

# basalt_pci_address ADDRESS: ADDRESS as 0000:05:00.0 (05:00.0 is taken too),
# or a failure for anything that is not a PCI address.
basalt_pci_address() {
    local address=${1,,}
    [[ $address == *:*:* ]] || address=0000:$address
    [[ $address =~ ^[0-9a-f]{4}:[0-9a-f]{2}:[0-9a-f]{2}\.[0-7]$ ]] || return 1
    printf '%s\n' "$address"
}

# basalt_card_minor PCI: the card's /dev/nvidia<N> number, or nothing when the
# NVIDIA driver does not drive it (no driver yet, vfio-pci, another driver).
basalt_card_minor() {
    [[ -r $BASALT_NVIDIA_PROC/gpus/$1/information ]] || return 0
    sed -n 's/^Device Minor:[[:space:]]*\([0-9][0-9]*\)[[:space:]]*$/\1/p' \
        "$BASALT_NVIDIA_PROC/gpus/$1/information" 2>/dev/null | head -n1
}

# basalt_minor_card N: the PCI address of /dev/nvidia<N>, or a failure.
basalt_minor_card() {
    local info minor
    for info in "$BASALT_NVIDIA_PROC"/gpus/*/information; do
        [[ -r $info ]] || continue
        minor=$(sed -n 's/^Device Minor:[[:space:]]*\([0-9][0-9]*\)[[:space:]]*$/\1/p' "$info" | head -n1)
        [[ $minor == "$1" ]] || continue
        info=${info%/information}
        basalt_pci_address "${info##*/}"
        return
    done
    return 1
}

# basalt_card_query PCI FIELD: nvidia-smi's FIELD (compute_cap, uuid,
# memory.total in MiB, ...) for the card at PCI, or a failure.
basalt_card_query() {
    local bus value
    while IFS=, read -r bus value; do
        bus=${bus//[[:space:]]/}; bus=${bus,,}
        [[ ${bus: -12} == "$1" ]] || continue
        value=${value#"${value%%[![:space:]]*}"}
        value=${value%"${value##*[![:space:]]}"}
        [[ -n $value && $value != '[N/A]' ]] || return 1
        printf '%s\n' "$value"
        return 0
    done < <(nvidia-smi --query-gpu="pci.bus_id,$2" --format=csv,noheader,nounits 2>/dev/null)
    return 1
}

# basalt_ada_cards: the PCI addresses of the NVIDIA driver's Ada Lovelace cards
# (compute capability 8.9), in PCI order.
basalt_ada_cards() {
    local bus cap
    while IFS=, read -r bus cap; do
        bus=${bus//[[:space:]]/}; bus=${bus,,}
        [[ ${cap//[[:space:]]/} == 8.9 && ${#bus} -ge 12 ]] && printf '%s\n' "${bus: -12}"
    done < <(nvidia-smi --query-gpu=pci.bus_id,compute_cap --format=csv,noheader 2>/dev/null) | sort
    return 0
}

# basalt_gpu_vram_mib N[,N...]: the memory of the cards /dev/nvidia<N> together,
# in MiB, or nothing when one of them cannot be read.
basalt_gpu_vram_mib() {
    command -v nvidia-smi >/dev/null 2>&1 || return 0
    local index card value total=0
    local -a indices
    IFS=, read -r -a indices <<< "$1"
    for index in "${indices[@]}"; do
        card=$(basalt_minor_card "$index") || return 0
        value=$(basalt_card_query "$card" memory.total) || return 0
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

# basalt_model_recommendation VRAM HOST_RAM CT_RAM DISK_GB: the best Qwen4 pack
# for the card (its "card" column), within a conservative budget: the routed
# experts plus 16 GiB for the server, host buffers and context in RAM, and the
# file plus 30 GiB for the OS, CUDA, source and build on disk. An unknown card
# (a dry run, no driver yet) is taken as 12 GB, the common RTX 40 size. Only
# the Qwen4 packs are suggested; Swift (a fine-tune) and Qwen3.6-35B-A3B are
# chosen by name. Empty means none fits.
basalt_model_recommendation() {
    local vram=${1:-} host_ram=${2:-} ct_ram=$3 disk_gb=$4
    local key file size experts card chosen=''
    [[ $vram =~ ^[0-9]+$ ]] || vram=12000
    while IFS='|' read -r key file _ _ size experts card; do
        [[ $file == Qwen4-35B-A3B* ]] || continue
        (( $(basalt_card_mib "$card") <= vram )) || continue
        # Values are in tenths of GiB; compare in MiB to avoid rounding down.
        (( size * 1024 + 300 * 1024 <= disk_gb * 10240 )) || continue
        (( experts * 1024 + 160 * 1024 <= ct_ram * 10 )) || continue
        if [[ $host_ram =~ ^[0-9]+$ ]]; then
            (( experts * 1024 + 160 * 1024 <= host_ram * 10 )) || continue
        fi
        chosen=$key
    done < <(basalt_model_rows)
    [[ -z $chosen ]] || printf '%s\n' "$chosen"
}

# basalt_model_experts_mib MODEL: the routed expert set (MiB) of a listed pack
# that keeps experts in RAM, by key or file name; nothing for another model.
basalt_model_experts_mib() {
    local experts
    experts=$(basalt_model_field "$1" 6) || return 0
    (( experts > 0 )) || return 0
    printf '%s\n' "$(( (experts * 1024 + 9) / 10 ))"
}

# The pack's architecture and what Basalt-Ada takes for it; install-target.sh
# holds an identical copy (test-provision.sh checks it).
# BEGIN shared pack architecture
# basalt_pack_arch MODEL: the Basalt architecture id an official pack needs in
# the engine, from its file name; nothing for a name this script does not know.
basalt_pack_arch() {
    case $1 in
        Qwen3.8-FN-*|Qwen4-35B-A3B*|Swift-Qwen4-*) echo qwen4exp ;;
        Qwen3.6-35B-A3B*) echo qwen35moe ;;
        Qwen3.8-27B*) echo qwen35 ;;
        DeepSeek-V4.1-Flash*) echo deepseek41 ;;
        Hy4-flash*) echo hy4flash ;;
        Inkling-2-Mini*) echo inkling2 ;;
        ERNIE-5.5-Flash*) echo ernie55 ;;
        Gemma-4-*) echo gemma4 ;;
        Mistral-5-Nano*) echo mistral5 ;;
        GLM5.3-Flash*|GLM-5.3-Flash*) echo glm5next ;;
    esac
}

# basalt_arch_limits ARCH: what Basalt-Ada's flag table and adapters
# (2026-12-20) give ARCH, as KV formats|KV formats that stream
# (--kv-resident)|several requests|most context tokens (empty: the installer's
# own limit)|most GPUs (empty: no limit here). fp16 passes no --kv, so a model
# whose own default is fp8 (DeepSeek, ERNIE, Mistral 5) keeps it. Basalt-Ada
# streams k8v4 on Qwen4 and Flash-Next, which upstream Basalt refuses; the
# Qwen3.x stacks stream fp16 and int8 only. ERNIE-5.5-Flash and GLM-5.3-Flash
# run one sequence (no --max-running).
basalt_arch_limits() {
    case $1 in
        qwen4exp) echo 'fp16 int8 nvfp4 k8v4 k8v5|fp16 int8 nvfp4 k8v4 k8v5|yes||' ;;
        qwen35) echo 'fp16 int8 nvfp4 k8v5|fp16 int8|yes|262144|' ;;
        qwen35moe) echo 'fp16 int8 nvfp4 k8v5|fp16 int8|yes|262144|1' ;;
        deepseek41) echo 'fp16 fp8||yes||' ;;
        hy4flash) echo 'fp16 fp8||yes||' ;;
        inkling2) echo 'fp16 fp8 int8 nvfp4||yes||' ;;
        ernie55) echo 'fp16 fp8||no||' ;;
        gemma4) echo 'fp16 fp8||yes|262144|1' ;;
        mistral5) echo 'fp16 fp8 int8||yes||' ;;
        glm5next) echo 'fp16||no||' ;;
    esac
}

# basalt_settings_problem MODEL: why the BASALT_ADA_* settings do not suit
# MODEL's architecture, as one line; nothing when they do or MODEL is not
# recognised.
basalt_settings_problem() {
    local arch kv stream slots most gpus own=''
    arch=$(basalt_pack_arch "$1")
    [[ -n $arch ]] || return 0
    if [[ $BASALT_ADA_BUILD_MODELS != all && ";$BASALT_ADA_BUILD_MODELS;" != *";$arch;"* ]]; then
        echo "$1 needs the $arch architecture: add it to BASALT_ADA_BUILD_MODELS (e.g. BASALT_ADA_BUILD_MODELS=${BASALT_ADA_BUILD_MODELS//;/,},$arch)."
        return 0
    fi
    IFS='|' read -r kv stream slots most gpus <<< "$(basalt_arch_limits "$arch")"
    # Community STQ and local EXL3 packs run on one card (peer and split are refused).
    case $1 in *-STQ-*|*-EXL3-*) gpus=1 ;; esac
    case $arch in deepseek41|ernie55|mistral5) own=' (fp16 passes no --kv, which keeps its own fp8 cache)' ;; esac
    if [[ $BASALT_ADA_KV == q4_0 ]]; then
        echo "Basalt no longer has a q4_0 KV cache (removed 2026-12-12): set BASALT_ADA_KV to one of ${kv// /, } (nvfp4 takes the memory q4_0 did)."
    elif [[ " $kv " != *" $BASALT_ADA_KV "* ]]; then
        echo "$1 takes no BASALT_ADA_KV=$BASALT_ADA_KV: use ${kv// / or }$own."
    elif (( BASALT_ADA_KV_RESIDENT > 0 )) && [[ -z $stream ]]; then
        echo "$1 does not stream its KV cache: set BASALT_ADA_KV_RESIDENT=0."
    elif (( BASALT_ADA_KV_RESIDENT > 0 )) && [[ " $stream " != *" $BASALT_ADA_KV "* ]]; then
        echo "$1 streams only a ${stream// / or } KV cache: set BASALT_ADA_KV_RESIDENT=0 or BASALT_ADA_KV to one of them."
    elif [[ $slots == no ]] && (( BASALT_ADA_PARALLEL != 1 )); then
        echo "$1 runs one request at a time: set BASALT_ADA_PARALLEL=1."
    elif [[ -n $most ]] && (( BASALT_ADA_CONTEXT > most )); then
        echo "$1 takes at most $most context tokens: lower BASALT_ADA_CONTEXT."
    elif [[ $gpus == 1 && $BASALT_ADA_GPUS == *,* ]]; then
        echo "$1 runs on one GPU: set BASALT_ADA_GPUS to a single card."
    elif [[ ${BASALT_ADA_DRAFTER:-auto} != auto && $arch != qwen4exp ]]; then
        # Only Qwen4 (qwen4exp) packs can hold several drafters (--drafter).
        echo "$1 drafts with its pack's own drafter only: set BASALT_ADA_DRAFTER=auto (BASALT_ADA_MTP=off drafts nothing)."
    fi
}

# basalt_gpu_mode: the --gpu-mode two or more cards start with; nothing for one
# card, which takes none. Basalt (0.5.7 on) refuses several cards without a mode
# and never picks one; auto is peer, its replacement for the old automatic use
# of a second card.
basalt_gpu_mode() {
    [[ $BASALT_ADA_GPUS == *,* ]] || return 0
    if [[ $BASALT_ADA_GPU_MODE == auto ]]; then echo peer; else echo "$BASALT_ADA_GPU_MODE"; fi
}

# basalt_arch_modes ARCH: the GPU modes ARCH takes and the most cards of each
# (upstream's docs/configuration/gpus.md, 2026-12-31); nothing when it runs on
# one card only. Of qwen4exp, only Qwen4-35B-A3B takes tensor.
basalt_arch_modes() {
    case $1 in
        qwen4exp) echo 'peer:4 split:8 tensor:2' ;;
        qwen35) echo 'peer:2 split:8' ;;
        deepseek41) echo 'peer:5 split:2' ;;
        hy4flash) echo 'peer:4 split:2' ;;
        inkling2) echo 'peer:2 split:2' ;;
        ernie55) echo 'peer:6 split:2' ;;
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
        [[ $BASALT_ADA_GPU_MODE == auto ]] ||
            echo "BASALT_ADA_GPU_MODE=$BASALT_ADA_GPU_MODE needs two or more cards in BASALT_ADA_GPUS: add a card, or set BASALT_ADA_GPU_MODE=auto."
        return 0
    fi
    cards=${BASALT_ADA_GPUS//[^,]/}
    cards=$(( ${#cards} + 1 ))
    if [[ $mode == tensor ]] && (( cards != 2 )); then
        echo "BASALT_ADA_GPU_MODE=tensor takes two cards, not $cards: change BASALT_ADA_GPUS."
        return 0
    fi
    arch=$(basalt_pack_arch "$1")
    [[ -n $arch ]] || return 0
    modes=$(basalt_arch_modes "$arch")
    [[ $arch != qwen4exp || $1 == *Qwen4-35B-A3B* ]] || modes=${modes% tensor:2}
    if [[ -z $modes ]]; then
        echo "$1 runs on one GPU: set BASALT_ADA_GPUS to a single card."
        return 0
    fi
    for entry in $modes; do
        names+="${names:+ or }${entry%:*}"
        [[ ${entry%:*} != "$mode" ]] || most=${entry#*:}
    done
    if [[ -z $most ]]; then
        echo "$1 takes no BASALT_ADA_GPU_MODE=$mode: use $names."
    elif (( cards > most )); then
        echo "$1 takes at most $most cards with BASALT_ADA_GPU_MODE=$mode: list fewer in BASALT_ADA_GPUS."
    elif [[ $arch == mistral5 && $mode == tensor ]] && (( BASALT_ADA_PARALLEL != 1 )); then
        echo "$1 runs one request at a time with BASALT_ADA_GPU_MODE=tensor: set BASALT_ADA_PARALLEL=1."
    elif [[ $mode != peer && ${BASALT_ADA_DRAFTER:-auto} == dmtp ]]; then
        echo "BASALT_ADA_DRAFTER=dmtp does not run with BASALT_ADA_GPU_MODE=$mode: use peer, or another drafter."
    fi
}
# END shared pack architecture

# basalt_pack_file_gib MODEL: the pack file's size in GiB, rounded up, for a
# listed pack or another published pack (Hugging Face sizes: Flash-Next
# UD-IQ3_XXS 81.6 GiB and UD-IQ4_XS 90.9 GiB; Gemma 4 26B A4B 18.4 GB, 31B
# 26.1 GB, 12B 14.4 GB; Hy4-flash-NVFP4 158.7 GB; DeepSeek UD-IQ1_M 260 GB);
# nothing for another file.
basalt_pack_file_gib() {
    local size
    case $1 in
        Qwen3.8-FN-UD-IQ3_XXS.basalt) echo 82; return 0 ;;
        Qwen3.8-FN-UD-IQ4_XS.basalt) echo 91; return 0 ;;
        Gemma-4-26B-A4B-it-NVFP4-F8.basalt) echo 18; return 0 ;;
        Gemma-4-31B-it-NVFP4-F8.basalt) echo 25; return 0 ;;
        Gemma-4-12B-it-F8.basalt) echo 14; return 0 ;;
        Hy4-flash-NVFP4.basalt) echo 148; return 0 ;;
        DeepSeek-V4.1-Flash-1017-UD-IQ1_M.basalt) echo 243; return 0 ;;
    esac
    size=$(basalt_model_field "$1" 5) || return 0
    printf '%s\n' "$(( (size + 9) / 10 ))"
}

# --- Streamed KV cache RAM ----------------------------------------------------
# install-target.sh carries identical copies of the functions below, so a run
# inside the CT warns the same way; test-provision.sh checks that they match.
# BEGIN shared KV RAM estimate
# basalt_kv_cell_bytes KV: bytes per context cell in the pinned RAM copy of a
# streamed cache: 12 QSA layers and the MTP drafter's, each 2 KV heads of 256
# dims (upstream qsa_real_shapes and kv_block_bytes): fp16 2048, int8 1056,
# k8v5 928 (Q8_0 keys and Q5_1 values), k8v4 816 (int8 keys and Q4_0 values,
# which Basalt-Ada streams) and nvfp4 576 (E2M1 codes with an E4M3 scale per 16
# values). The Flash-Next/Qwen4 geometry: an estimate for the other packs.
basalt_kv_cell_bytes() {
    case $1 in
        fp16) echo $((13 * 2048)) ;;
        int8) echo $((13 * 1056)) ;;
        k8v5) echo $((13 * 928)) ;;
        k8v4) echo $((13 * 816)) ;;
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
    printf 'Warning: the streamed KV cache pins about %s GiB of RAM; with %s that is about %s GiB, more than %s (%s GiB). Basalt-Ada may fail to pin the cache or start with fewer experts in RAM. Add RAM, lower BASALT_ADA_CONTEXT, choose a smaller BASALT_ADA_KV (int8 is half of fp16, nvfp4 about half of int8), or set BASALT_ADA_KV_RESIDENT=0 to keep the cache in VRAM.\n' \
        "$(basalt_gib "$kv")" "$with" "$(basalt_gib "$need")" "$what" "$(basalt_gib "$limit")"
}
# END shared KV RAM estimate
