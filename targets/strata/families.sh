#!/usr/bin/env bash
# Strata's model families, as setup.py lists them at the tested commit
# (STRATA_DEFAULT_COMMIT). provision-lxc.sh and the router installer source
# this file for their family and size menus and the KV cache question;
# install-target.sh sources it in the CT for a family's default size and KV
# cache formats. test-pinned-upstream.py checks every row against upstream's
# setup.py (FAMILIES with MODELS, OWN_PATH_FAMILIES, HY4_FAMILIES,
# INKLING_FAMILIES, LING32_FAMILIES, QWEN4_FAMILIES and the --kv handling of
# each install path), so a pin move that adds, drops or renames a family or a
# size fails there first.
#
# Fields: family|engine|default size|title|sizes (RAM GB each, setup's own
# estimate, rounded up)|KV cache formats (the first is the default)|drafters
# (STRATA_DRAFTER: auto first, Strata's own choice; see below)
#   engine  flash    the Qwen3.8-Flash-Next engine (the families Strata began
#                    with); KV cache int8, k8v4 or q4_0, streamed to RAM from
#                    a 64K context when it fits there
#           q36      the Qwen3.6-35B-A3B engine (strata-q36): fp16 or fp8
#                    (setup's --kv takes no fp32 or fp4, its other widths)
#           hy4      Tencent Hy4-Flash's own engine (strata-hy4): int8 or fp16
#           inkling  Inkling-2-Mini's own engine (strata-inkling): fp16, fp8,
#                    k8v8 or k8v4
#           ling32   Ling-3.2-Air's own engine (strata-ling32): no --kv
#           qwen4    the Qwen4-35B-A3B engine (strata-q4-lite): int8, k8v4,
#                    q4_0, fp8 or fp16
#           nemochonk  Mistral 5 Nano NemoChonk's own engine
#                    (strata-nemochonk): bf16, q8_0 or q4_0
# auto passes no --kv: setup's own choice for the engine (for qwen4, int8
# stepped down to k8v4 and q4_0 while the context does not fit).
# Drafting (speculative decoding: a small draft layer or model guesses the next
# tokens and the model checks them in one step), two settings as PolyStrata's:
#   STRATA_MTP      auto (setup's default: on wherever the model has a drafter),
#                   on, or off (no drafter: frees about 1 GB of VRAM, and the
#                   ~5 GB MTP download of the flash and q36 families, at the
#                   price of speed). Every family listed here takes all three.
#   STRATA_DRAFTER  which drafter, the last field: auto (setup's and the
#                   server's Auto rule); mtp the MTP draft layer; dflash2 the
#                   DFlash2 drafter (Qwen3.8-Flash-Next qwen, gyro, unsloth and
#                   the Coder by name: strata_control/drafting.py
#                   SUPPORTED_FAMILIES and NAMED_ONLY_FAMILIES; Inkling's only
#                   drafter; Qwen4-35B-A3B by name, on NVIDIA sm_75 and newer:
#                   drafting.py QWEN4_REPO, qwen4_arch_ok); dfly2 Hy4-Flash's own drafter (hy4_family.DRAFTERS).
#                   Families with one drafter list auto only.
# hy4-flash lists dfly2 and mtp: strata_drafter_choices gives its SQ sizes
# dfly2 and its *_MTP_* GGUF sizes mtp (the only ones with that layer).
strata_catalog() {
    cat <<'CATALOG'
qwen|flash|IQ2_XS|Qwen3.8-Flash-Next|Q2_0:48 IQ2_XS:48 IQ3_XXS:60 IQ3_S:62|int8 k8v4 q4_0|auto mtp dflash2
swift|flash|IQ2_XS|Swift 1.5 (Qwen3.8-Flash-Next fine-tune, shorter thinking)|IQ2_XS:48 IQ3_XXS:60 IQ3_S:62|int8 k8v4 q4_0|auto mtp
coder|flash|IQ1_M|Qwen3.8-Flash-Next Coder (half the experts)|IQ1_M:32|int8 k8v4 q4_0|auto mtp dflash2
unsloth|flash|UD-IQ4_XS|Qwen3.8-Flash-Next (Unsloth quantizations)|UD-IQ4_XS:48 UD-Q4_K_XL:48 UD-Q5_K_XL:108 UD-Q6_K_XL:118 Q8_0:136 UD-IQ1_M:48 UD-Q2_0:48 UD-IQ2_XS:48 UD-Q2_K_XL:48 UD-IQ3_XXS:48 UD-Q3_K_XL:48 UD-IQ4_XS-v31:48|int8 k8v4 q4_0|auto mtp dflash2
gyro|flash|Gyro-S|Qwen3.8-Flash-Next (Gyro, smallest sizes)|Gyro-S:28 Gyro-M:35|int8 k8v4 q4_0|auto mtp dflash2
nvfp4|flash|NVFP4|Qwen3.8-Flash-Next (NVFP4 experts)|NVFP4:80 NVFP4-NVIDIA:80 NVFP4-QAD:80|int8 k8v4 q4_0|auto mtp
qwen36|q36|UD-Q4_K_XL|Qwen3.6-35B-A3B|UD-Q4_K_XL:32 UD-Q6_K_XL:44 Q8_0:52|auto fp16 fp8|auto
ornith|q36|Q4_K_M|Ornith 1.5 35B-A3B|Q4_K_M:22 Q5_K_M:26 Q6_K:30 Q8_0:38|auto fp16 fp8|auto
hy4-flash|hy4|SQ-64|Tencent Hy4-Flash 220B-A12B|SQ-64:62 SQ-96:90 SQ-128:114 Q4_K_M_MTP_Q8_0:128 Q4_K_M_MTP_Q8_0_Prune25:96|auto int8 fp16|auto dfly2 mtp
inkling-2-mini|inkling|SQ-20|Inkling 2 Mini|SQ-20:20 SQ-15:15 SQ-10:11 GSQ-RCO-IQ3_S:12 UD-Q4_K_XL:18|auto fp16 fp8 k8v8 k8v4|auto dflash2
ling-3.2-air|ling32|SQ-96|inclusionAI Ling-3.2-Air|SQ-96:16|auto|auto
qwen4-35b-a3b|qwen4|Compact|Qwen4-35B-A3B|Compact:27 Balanced:37 Ultra:40 UD-Q4_K_XL:37 UD-IQ4_XS:33 UD-IQ3_XXS:29 UD-Q5_K_XL:44 UD-Q6_K_XL:53 UD-Q8_K_XL:63 UD-Q4_K_M:36 GSQ-RCO-IQ2_S:36 GSQ-RCO-Q2_K_XL:37 GSQ-RCO-IQ3_XXS:38 GSQ-RCO-IQ3_S:39 GSQ-RCO-IQ3_XXS-abliterated:38 GSQ-RCO-IQ2_S-abliterated:36 UkisAI-GSQ-RCO-IQ2_S:36 UkisAI-GSQ-RCO-Q2_K_XL:37 UkisAI-GSQ-RCO-IQ3_XXS:38 UkisAI-GSQ-RCO-IQ3_S:39 GSQ-RCO-Q3_K_XXS:37 GSQ-RCO-Q3_K:39 GSQ-RCO-Q3_K_XL:41 GSQ-RCO-Q4_K_S:43|auto int8 k8v4 q4_0 fp8 fp16|auto dflash2
nemochonk|nemochonk|Ultra|Mistral 5 Nano NemoChonk-Nano-95B-A7B|Ultra:16 Compact:16|auto bf16 q8_0 q4_0|auto
CATALOG
}

# strata_all_kv: every STRATA_KV value some family takes. A family this file
# does not list (one a newer pin adds) takes any of them, int8 first: its
# default, as for every family before this file (setup.sh --help and setup
# itself judge the rest).
strata_all_kv() { printf 'int8 auto k8v4 q4_0 fp16 fp8 k8v8 bf16 q8_0\n'; }

# strata_family_field FAMILY N: field N (1-based) of FAMILY's row; fails for a
# family the catalog does not list.
strata_family_field() {
    local family=$1 n=$2 row
    row=$(strata_catalog | awk -F'|' -v f="$family" '$1 == f { print; exit }')
    [[ -n $row ]] || return 1
    cut -d'|' -f"$n" <<< "$row"
}
strata_family_engine() { strata_family_field "$1" 2; }
strata_family_default() { strata_family_field "$1" 3; }
strata_family_title() { strata_family_field "$1" 4; }

# strata_family_models FAMILY: the family's sizes, one per line.
strata_family_models() {
    local sizes size
    sizes=$(strata_family_field "$1" 5) || return 1
    for size in $sizes; do printf '%s\n' "${size%%:*}"; done
}

# strata_model_ram_gb_for FAMILY MODEL: setup's RAM estimate for MODEL (GB),
# or nothing when the catalog does not know it.
strata_model_ram_gb_for() {
    local sizes size
    sizes=$(strata_family_field "$1" 5) || return 0
    for size in $sizes; do
        [[ ${size%%:*} == "$2" ]] && { printf '%s\n' "${size#*:}"; return 0; }
    done
    return 0
}

# strata_kv_choices FAMILY: the STRATA_KV values FAMILY accepts, space
# separated, its default first. A family the catalog does not list gets every
# value (setup.sh --help and setup itself judge it).
strata_kv_choices() {
    strata_family_field "$1" 6 2>/dev/null || strata_all_kv
}
strata_kv_default() { local c; c=$(strata_kv_choices "$1"); printf '%s\n' "${c%% *}"; }

# strata_all_drafters: every STRATA_DRAFTER value some family takes.
strata_all_drafters() { printf 'auto mtp dflash2 dfly2\n'; }

# strata_mtp_choices FAMILY: the STRATA_MTP values FAMILY takes: auto, on and
# off for every family listed, auto only for one the catalog does not list
# (this target does not know what its engine drafts with).
strata_mtp_choices() {
    if strata_family_field "$1" 1 >/dev/null 2>&1; then printf 'auto on off\n'; else printf 'auto\n'; fi
}

# strata_drafter_choices FAMILY [MODEL]: the STRATA_DRAFTER values FAMILY (and
# MODEL, for hy4-flash) takes, auto first; auto only for a family the catalog
# does not list.
strata_drafter_choices() {
    local choices
    choices=$(strata_family_field "$1" 7 2>/dev/null) || { printf 'auto\n'; return 0; }
    if [[ $1 == hy4-flash && -n ${2:-} ]]; then
        if [[ $2 == *_MTP_* ]]; then choices=${choices/ dfly2/}; else choices=${choices/ mtp/}; fi
    fi
    printf '%s\n' "$choices"
}

# strata_menu_families: family|description rows for a menu.
strata_menu_families() {
    local family engine title note
    while IFS='|' read -r family engine _ title _; do
        case $engine in
            flash) note='' ;;
            *) note=', its own engine' ;;
        esac
        printf '%s|%s%s\n' "$family" "$title" "$note"
    done < <(strata_catalog)
}

# strata_menu_models FAMILY: model|description rows for a menu.
strata_menu_models() {
    local sizes size
    sizes=$(strata_family_field "$1" 5) || return 1
    for size in $sizes; do printf '%s|about %s GB of RAM\n' "${size%%:*}" "${size#*:}"; done
}
