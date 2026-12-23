# shellcheck shell=bash
# Magnitude's recommended models, for the menus of provision-lxc.sh and the OSR
# installer and the quant choice of install-target.sh. Sourced, never run.
#
# ID|name|quants, smallest first|GB of the smallest|GB of the largest|score|license
# GB counts the quant with its image projector and drafter. The score is
# Magnitude's "intelligence": percent of the best model on current benchmarks.
# A quant's full ID is <ID>:gguf:<quant>. test-pinned-upstream.py keeps the
# table equal to inference/catalog/models.json at the tested release.
magnitude_catalog() {
    cat <<'CATALOG'
lfm3-1.7b|Liquid LFM3 1.7B|q4-qat q8|1.0|1.8|18|lfm1.0
qwen3.5-4b|Qwen3.5 4B|q4 q5 q6 q8|5.0|8.1|20|apache-2.0
gemma-4-12b-it-qat|Gemma 4 12B|q4|7.3|7.3|21|apache-2.0
nemotron-3.5-bolt-e4b|Nemotron 3.5 Bolt E4B|q4|8.9|8.9|15|openmdw-1.1
qwen3.8-27b|Qwen3.8 27B|iq2 iq3 q4 q6|13.2|29.2|44|apache-2.0
muse-glimmer-1.5-30b|Muse Glimmer 1.5 30B|iq2-qat iq3-qat q4-qat|13.8|20.9|60|apache-2.0
inkling-2-mini|Inkling 2 Mini|q2 iq3 nvfp4|12.1|21.2|44|apache-2.0
qwen3.6-35b-a3b|Qwen3.6 35B-A3B|q2 q3 q4 q6|14.8|34.8|29|apache-2.0
muse-glimmer-30b|Muse Glimmer 30B|q4 q5 q6 q8|21.6|38.0|33|apache-2.0
nemotron-3.5-bolt-74b-a9b|Nemotron 3.5 Bolt 74B-A9B|iq2-qat|26.5|26.5|30|openmdw-1.1
mistral-5-nano-95b|Mistral 5 Nano 95B|iq2 iq3 mxfp4|36.4|65.2|62|mistral-5-ecosystem-open-weight-license
qwen4-35b-a3b|Qwen4 35B-A3B|iq2 iq3 nvfp4 q6 q8|37.7|64.9|43|apache-2.0
nemotron-3.5-super-vl-120b-a12b|Nemotron 3.5 Super VL 120B-A12B|q2 q3 q4 q6|62.6|125.8|38|openmdw-1.1
qwen3.8-flash-next|Qwen3.8 Flash Next|q2 iq3 nvfp4 q6|71.0|173.8|51|apache-2.0 nvidia-open-model-license qwen-community-1.0
glm-5.3-flash|GLM-5.3 Flash|iq2 iq3 nvfp4|104.2|188.0|49|mit
mistral-5-flash-422b|Mistral 5 Flash 422B|iq2 iq3 mxfp4|131.5|261.7|68|mistral-5-ecosystem-open-weight-license
inkling-2-small|Inkling 2 Small|iq2 q3 nvfp4|195.3|394.2|64|apache-2.0
deepseek-v4.1-flash|DeepSeek V4.1 Flash|iq2 iq3 mxfp4|258.7|511.3|70|mit
CATALOG
}

# magnitude_model_row ID: its catalog row; fails for an ID not listed.
magnitude_model_row() {
    local row
    while IFS= read -r row; do
        if [[ ${row%%|*} == "$1" ]]; then printf '%s\n' "$row"; return 0; fi
    done < <(magnitude_catalog)
    return 1
}

# magnitude_model_quants ID: its quant IDs (<ID>:gguf:<quant>), largest first.
magnitude_model_quants() {
    local row quants quant out=''
    row=$(magnitude_model_row "$1") || return 1
    IFS='|' read -r _ _ quants _ <<< "$row"
    for quant in $quants; do out="$1:gguf:$quant"$'\n'"$out"; done
    printf '%s' "$out"
}

# magnitude_valid_model REF: none, auto, a catalog ID, or a reference Magnitude
# takes (a model ID, owner/repo[:QUANT] or a huggingface.co link). A bare word
# that is no catalog ID is a typing error, so it is refused here.
magnitude_valid_model() {
    [[ $1 == none || $1 == auto ]] && return 0
    magnitude_model_row "$1" >/dev/null && return 0
    [[ ${#1} -le 400 && $1 =~ ^[A-Za-z0-9][A-Za-z0-9._:/+@-]*$ && $1 != *..* && $1 == *[:/]* ]]
}

# magnitude_model_label REF: how summaries name it.
magnitude_model_label() {
    local row name low high
    case $1 in
        ''|none) echo 'none (add one later)'; return 0 ;;
        auto) echo "auto: Magnitude's first recommendation for this CT"; return 0 ;;
    esac
    if row=$(magnitude_model_row "$1"); then
        IFS='|' read -r _ name _ low high _ <<< "$row"
        if [[ $low == "$high" ]]; then printf '%s (%s GB)\n' "$name" "$low"
        else printf '%s (%s to %s GB; Magnitude picks the quant for this CT)\n' "$name" "$low" "$high"; fi
    else
        printf '%s\n' "$1"
    fi
}

# magnitude_fits_disk ID DISK_BYTES: does its smallest quant fit? Unknown
# (empty) disk or an ID not in the catalog counts as yes; Magnitude itself
# checks the space, and the memory, before it downloads.
magnitude_fits_disk() {
    local row low
    [[ $2 =~ ^[0-9]+$ ]] || return 0
    row=$(magnitude_model_row "$1") || return 0
    IFS='|' read -r _ _ _ low _ <<< "$row"
    (( ${low/./} * 100000000 <= $2 ))
}

# magnitude_choose_model INTERACTIVE [DISK_BYTES]: sets and exports
# MAGNITUDE_MODEL. A preset one is only checked. Unattended runs without one
# download nothing. "none" is also an answer already given.
magnitude_choose_model() {
    local interactive=$1 disk=${2:-} answer row id name quants low high score license n why
    if [[ -z ${MAGNITUDE_MODEL:-} && $interactive != true ]]; then
        printf 'Magnitude: no model is downloaded unattended; set MAGNITUDE_MODEL=auto (its recommendation for this CT) or an ID of model-select.sh.\n' >&2
        MAGNITUDE_MODEL=none
    fi
    if [[ -z ${MAGNITUDE_MODEL:-} ]]; then
        {
            printf '\n== Magnitude model ==\n'
            printf '  Magnitude measures the CT and picks the quant that runs well on it, keeping experts\n'
            printf '  that do not fit the GPU in RAM or on disk. Sizes include image input and drafter.\n'
            printf '    a) auto                          its first recommendation for this CT (suggested)\n'
            n=0
            while IFS='|' read -r id name quants low high score license; do
                n=$((n + 1)); why=''
                magnitude_fits_disk "$id" "$disk" || why='; too large for the disk'
                [[ $low == "$high" ]] || low="$low-$high"
                printf '   %2d) %-30s %-32s %12s GB  score %s  %s%s\n' "$n" "$id" "$name" "$low" "$score" "$license" "$why"
            done < <(magnitude_catalog)
            printf '  Or a Hugging Face GGUF of a family it runs: owner/repo or owner/repo:QUANT.\n'
        } >&2
        while true; do
            printf '  Model (number, ID, a, or n for none) [Enter: auto]: ' >&2
            IFS= read -r answer || { printf '\n' >&2; return 1; }
            case ${answer,,} in
                ''|a|auto) MAGNITUDE_MODEL=auto; break ;;
                n|0|none) MAGNITUDE_MODEL=none; break ;;
            esac
            if [[ $answer =~ ^[0-9]{1,3}$ ]]; then
                row=$(magnitude_catalog | sed -n "$((10#$answer))p")
                [[ -n $row ]] || { printf '    Choose a number from the list.\n' >&2; continue; }
                answer=${row%%|*}
            fi
            magnitude_valid_model "$answer" || { printf '    Answer a number from the list, an ID, or owner/repo[:QUANT].\n' >&2; continue; }
            magnitude_fits_disk "$answer" "$disk" || { printf '    %s does not fit the CT'"'"'s disk.\n' "$answer" >&2; continue; }
            MAGNITUDE_MODEL=$answer; break
        done
    fi
    magnitude_valid_model "$MAGNITUDE_MODEL" || {
        printf 'MAGNITUDE_MODEL must be none, auto, an ID of model-select.sh, or a Hugging Face owner/repo[:QUANT].\n' >&2
        return 1
    }
    magnitude_fits_disk "$MAGNITUDE_MODEL" "$disk" || {
        printf '%s does not fit the CT'"'"'s disk.\n' "$MAGNITUDE_MODEL" >&2
        return 1
    }
    export MAGNITUDE_MODEL
}
