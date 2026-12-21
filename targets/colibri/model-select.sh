#!/usr/bin/env bash
# Colibri's model catalog and the menu that picks one, shared by the OSR
# installer, provision-lxc.sh (create and --reconfigure), tools/upgrade-all.sh
# and install-target.sh (in the CT).
#
# Every model of colibri's own catalog at the tested pin
# 3f367b9bd0b426db1856948c0df94219e1b1a0b7 (c/setup_catalog.py: id, name,
# repo, disk_gb, ram_min_gb, ram_good_gb, rank, size_class, modality, include,
# exclude, post_install), in three groups, each smallest first:
#   chat-ram   chat models that run from RAM (size_class small)
#   chat-disk  chat models whose experts stream from disk (size_class large)
#   image      text-to-image models (modality image), served on
#              POST /v1/images/generations instead of chat
# Each is pinned to a Hugging Face commit (the catalog follows main except for
# Qwen3.8-Flash-Next, whose pin is upstream's), so a download is always the
# same files; colibri's downloader checks every file against that commit's
# SHA-256 listing. A model with an include list takes only those files of its
# repository (several GGUF quantizations share one repository and commit; the
# download manifest's file list tells them apart). test-pinned-upstream.py
# keeps this table equal to the catalog. Move a pin only after checking the new
# commit with this target.
#
# One model is served at a time (coli serve runs one per process); picking
# another replaces it, whatever its group.

COLIBRI_MODEL_IDS=(bonsai-4b bonsai-9b bonsai-27b qwen38-27b-iq2
                   inkling2-mini-iq2 qwen3-coder-q3 qwen38-27b qwen3-coder
                   inkling2-mini flint-q3 qwen3-coder-30b qwen36-35b flint
                   qwen4-35b qwen4-35b-iq3
                   qwen38-flash-next-iq2xs deepseek-v4-flash-reap
                   qwen38-flash-next-iq3 deepseek-v4-flash mimo-v2.6-flash
                   qwen38-flash-next glm-5.3 glm-5.2 inkling mimo-v2.6-pro
                   kimi-k3 kimi-k3.1-pro
                   qwen-image-2.1-turbo qwen-image-2.1)
COLIBRI_MODEL_GROUPS=(chat-ram chat-disk image)

# colibri_model_details ID: set COLIBRI_MODEL_NAME, _REPO, _REVISION, _GB (the
# download, GB of 10^9 bytes), _MIN_MIB and _GOOD_MIB (the catalog's RAM in GB,
# counted as GiB), _TYPE (its group), _RANK (the catalog's: higher is more
# capable), _INCLUDE (the only repository paths downloaded, space-separated
# globs; empty: the whole repository), _EXCLUDE (repository paths the engine
# never reads, space-separated globs), _FORMER_REPOS (names the repository had
# in an earlier catalog, for downloads made then), _POST (tool:file, a step
# after the download), _NOTE (a licence
# limit worth showing), _LANES (the GPU backends its engine has, from the
# GPU column of colibri's README model tables; the CPU always works) and
# _SERVED (for an image model, the id colibri serves it as: the router's
# image model name) and _MTP (the engine's own switch for drafting with the
# model's MTP head, which COLIBRI_MTP=on|off sets to 1|0: Q36_MTP for qwen36's
# dense GGUFs with a head, Q38_MTP for qwen38's Qwen3.8-Flash-Next, DRAFT for
# colibri.c's GLM; empty: no head this target can switch, COLIBRI_MTP=auto only,
# _DRAFTER and _DRAFTER_GB (the DFlash2 drafter made for the model, <repository>@<commit>,
# and its size, for COLIBRI_DRAFTER=dflash2: qwen36.c and qwen38.c on CUDA read it from
# COLI_DFLASH; empty: none).
# The COLIBRI_MODEL_* values are read by the scripts that source this file.
# shellcheck disable=SC2034
colibri_model_details() {
    COLIBRI_MODEL_INCLUDE='' COLIBRI_MODEL_EXCLUDE='' COLIBRI_MODEL_FORMER_REPOS='' COLIBRI_MODEL_POST='' COLIBRI_MODEL_NOTE=''
    COLIBRI_MODEL_TYPE=chat-disk COLIBRI_MODEL_LANES='cuda vulkan'
    COLIBRI_MODEL_SERVED='' COLIBRI_MODEL_MTP='' COLIBRI_MODEL_DRAFTER='' COLIBRI_MODEL_DRAFTER_GB=''
    case $1 in
        bonsai-4b)
            COLIBRI_MODEL_NAME='Ternary-Bonsai-2-4B Q2_0'
            COLIBRI_MODEL_REPO=prism-ml/Ternary-Bonsai-2-4B-gguf
            COLIBRI_MODEL_REVISION=8d6557168168f91ea6697a4a49ed2ef622b53adb
            COLIBRI_MODEL_GB=1.21 COLIBRI_MODEL_MIN_MIB=3072 COLIBRI_MODEL_GOOD_MIB=4096 COLIBRI_MODEL_RANK=12 COLIBRI_MODEL_TYPE=chat-ram
            COLIBRI_MODEL_INCLUDE=Ternary-Bonsai-2-4B-Q2_0.gguf COLIBRI_MODEL_POST=gguf_link:gguf.json COLIBRI_MODEL_NOTE='Prism ML asks for a credit line where it is deployed' ;;
        bonsai-9b)
            COLIBRI_MODEL_NAME='Ternary-Bonsai-2-9B Q2_0'
            COLIBRI_MODEL_REPO=prism-ml/Ternary-Bonsai-2-9B-gguf
            COLIBRI_MODEL_REVISION=82265ccc78ddaac4700286a35e9badcc32376dd9
            COLIBRI_MODEL_GB=2.56 COLIBRI_MODEL_MIN_MIB=4096 COLIBRI_MODEL_GOOD_MIB=6144 COLIBRI_MODEL_RANK=18 COLIBRI_MODEL_TYPE=chat-ram
            COLIBRI_MODEL_INCLUDE=Ternary-Bonsai-2-9B-Q2_0.gguf COLIBRI_MODEL_POST=gguf_link:gguf.json COLIBRI_MODEL_NOTE='Prism ML asks for a credit line where it is deployed' ;;
        bonsai-27b)
            COLIBRI_MODEL_NAME='Ternary-Bonsai-2.5-27B Q2_0'
            COLIBRI_MODEL_REPO=prism-ml/Ternary-Bonsai-2.5-27B-GGUF
            COLIBRI_MODEL_REVISION=28a7093cc25bc151cc2b284c5570f12ce343fdcf
            COLIBRI_MODEL_GB=7.91 COLIBRI_MODEL_MIN_MIB=10240 COLIBRI_MODEL_GOOD_MIB=12288 COLIBRI_MODEL_RANK=35 COLIBRI_MODEL_TYPE=chat-ram
            COLIBRI_MODEL_INCLUDE=Ternary-Bonsai-2.5-27B-Q2_0-mtp.gguf COLIBRI_MODEL_POST=gguf_link:gguf.json COLIBRI_MODEL_NOTE='Prism ML asks for a credit line where it is deployed'
            COLIBRI_MODEL_MTP=Q36_MTP ;;
        qwen38-27b-iq2)
            COLIBRI_MODEL_NAME='Qwen3.8-27B UD-IQ2_XXS'
            COLIBRI_MODEL_REPO=unsloth/Qwen3.8-27B-GGUF
            COLIBRI_MODEL_REVISION=4af51b3542f775b0a8e4b310bfb3f17e01c306c9
            COLIBRI_MODEL_DRAFTER=z-lab/Qwen3.8-27B-DFlash2@50307d4c4cde6860d4eee73e2547cd786fe8e8a4 COLIBRI_MODEL_DRAFTER_GB=3.85
            COLIBRI_MODEL_GB=8.58 COLIBRI_MODEL_MIN_MIB=10240 COLIBRI_MODEL_GOOD_MIB=12288 COLIBRI_MODEL_RANK=30 COLIBRI_MODEL_TYPE=chat-ram
            COLIBRI_MODEL_INCLUDE='Qwen3.8-27B-UD-IQ2_XXS.gguf MTP/mtp-Qwen3.8-27B-Q4_0.gguf' COLIBRI_MODEL_POST=gguf_link:gguf.json
            COLIBRI_MODEL_MTP=Q36_MTP ;;
        inkling2-mini-iq2)
            COLIBRI_MODEL_NAME='Inkling-2-Mini UD-IQ2_XXS'
            COLIBRI_MODEL_REPO=unsloth/Inkling-2-Mini-GGUF
            COLIBRI_MODEL_REVISION=8078d149286eec7193795413b9e0643da6d11fa1
            COLIBRI_MODEL_GB=9.1 COLIBRI_MODEL_MIN_MIB=4096 COLIBRI_MODEL_GOOD_MIB=12288 COLIBRI_MODEL_RANK=25 COLIBRI_MODEL_TYPE=chat-ram
            COLIBRI_MODEL_INCLUDE='Inkling-2-Mini-UD-IQ2_XXS.gguf mmproj-F16.gguf' COLIBRI_MODEL_POST=gguf_link:gguf.json ;;
        qwen3-coder-q3)
            COLIBRI_MODEL_NAME='Qwen3-Coder-30B-A3B UD-Q3_K_XL'
            COLIBRI_MODEL_REPO=unsloth/Qwen3-Coder-30B-A3B-Instruct-GGUF
            COLIBRI_MODEL_REVISION=b17cb02dd882d5b6ab62fc777ad2995f19668350
            COLIBRI_MODEL_GB=13.81 COLIBRI_MODEL_MIN_MIB=7168 COLIBRI_MODEL_GOOD_MIB=15360 COLIBRI_MODEL_RANK=18 COLIBRI_MODEL_TYPE=chat-ram
            COLIBRI_MODEL_INCLUDE=Qwen3-Coder-30B-A3B-Instruct-UD-Q3_K_XL.gguf COLIBRI_MODEL_POST=gguf_link:gguf.json ;;
        qwen38-27b)
            COLIBRI_MODEL_NAME='Qwen3.8-27B UD-Q4_K_XL'
            COLIBRI_MODEL_REPO=unsloth/Qwen3.8-27B-GGUF
            COLIBRI_MODEL_REVISION=4af51b3542f775b0a8e4b310bfb3f17e01c306c9
            COLIBRI_MODEL_DRAFTER=z-lab/Qwen3.8-27B-DFlash2@50307d4c4cde6860d4eee73e2547cd786fe8e8a4 COLIBRI_MODEL_DRAFTER_GB=3.85
            COLIBRI_MODEL_GB=17.66 COLIBRI_MODEL_MIN_MIB=20480 COLIBRI_MODEL_GOOD_MIB=24576 COLIBRI_MODEL_RANK=38 COLIBRI_MODEL_TYPE=chat-ram
            COLIBRI_MODEL_INCLUDE=Qwen3.8-27B-UD-Q4_K_XL.gguf COLIBRI_MODEL_POST=gguf_link:gguf.json ;;
        qwen3-coder)
            COLIBRI_MODEL_NAME='Qwen3-Coder-30B-A3B UD-Q4_K_XL'
            COLIBRI_MODEL_REPO=unsloth/Qwen3-Coder-30B-A3B-Instruct-GGUF
            COLIBRI_MODEL_REVISION=b17cb02dd882d5b6ab62fc777ad2995f19668350
            COLIBRI_MODEL_GB=17.67 COLIBRI_MODEL_MIN_MIB=8192 COLIBRI_MODEL_GOOD_MIB=18432 COLIBRI_MODEL_RANK=20 COLIBRI_MODEL_TYPE=chat-ram
            COLIBRI_MODEL_INCLUDE=Qwen3-Coder-30B-A3B-Instruct-UD-Q4_K_XL.gguf COLIBRI_MODEL_POST=gguf_link:gguf.json ;;
        inkling2-mini)
            COLIBRI_MODEL_NAME='Inkling-2-Mini UD-Q4_K_XL'
            COLIBRI_MODEL_REPO=unsloth/Inkling-2-Mini-GGUF
            COLIBRI_MODEL_REVISION=8078d149286eec7193795413b9e0643da6d11fa1
            COLIBRI_MODEL_GB=18.3 COLIBRI_MODEL_MIN_MIB=6144 COLIBRI_MODEL_GOOD_MIB=21504 COLIBRI_MODEL_RANK=30 COLIBRI_MODEL_TYPE=chat-ram
            COLIBRI_MODEL_INCLUDE='Inkling-2-Mini-UD-Q4_K_XL.gguf mmproj-F16.gguf' COLIBRI_MODEL_POST=gguf_link:gguf.json ;;
        flint-q3)
            COLIBRI_MODEL_NAME='Flint UD-Q3_K_XL'
            COLIBRI_MODEL_REPO=unsloth/flint-GGUF
            COLIBRI_MODEL_REVISION=20468edfc38ab43d6914cc88b08cbecb05d0fc62
            COLIBRI_MODEL_GB=18.49 COLIBRI_MODEL_MIN_MIB=7168 COLIBRI_MODEL_GOOD_MIB=21504 COLIBRI_MODEL_RANK=27 COLIBRI_MODEL_TYPE=chat-ram
            COLIBRI_MODEL_INCLUDE=flint-UD-Q3_K_XL.gguf COLIBRI_MODEL_POST=gguf_link:gguf.json ;;
        qwen3-coder-30b)
            COLIBRI_MODEL_NAME='Qwen3-Coder-30B-A3B int4'
            COLIBRI_MODEL_REPO=Colibri-Engine/Qwen3-Coder-30B-A3B-colibri-int4
            COLIBRI_MODEL_REVISION=d839110a17d31b4e6fa9f3d973b751f779b6b9c6
            COLIBRI_MODEL_GB=19.4 COLIBRI_MODEL_MIN_MIB=8192 COLIBRI_MODEL_GOOD_MIB=18432 COLIBRI_MODEL_RANK=20 COLIBRI_MODEL_TYPE=chat-ram
            COLIBRI_MODEL_FORMER_REPOS=Justvugg/Qwen3-Coder-30B-A3B-colibri-int4 ;;
        qwen36-35b)
            COLIBRI_MODEL_NAME=Qwen3.6-35B-A3B
            COLIBRI_MODEL_REPO=Kreuzzelg/qwen36-35b-a3b-colibri-i4-gs64
            COLIBRI_MODEL_REVISION=c619aa594ad1e70af82168fb6b4878427896e21c
            COLIBRI_MODEL_GB=23.1 COLIBRI_MODEL_MIN_MIB=10240 COLIBRI_MODEL_GOOD_MIB=20480 COLIBRI_MODEL_RANK=30 COLIBRI_MODEL_TYPE=chat-ram ;;
        flint)
            COLIBRI_MODEL_NAME='Flint UD-Q4_K_XL'
            COLIBRI_MODEL_REPO=unsloth/flint-GGUF
            COLIBRI_MODEL_REVISION=20468edfc38ab43d6914cc88b08cbecb05d0fc62
            COLIBRI_MODEL_GB=25.05 COLIBRI_MODEL_MIN_MIB=8192 COLIBRI_MODEL_GOOD_MIB=28672 COLIBRI_MODEL_RANK=29 COLIBRI_MODEL_TYPE=chat-ram
            COLIBRI_MODEL_INCLUDE=flint-UD-Q4_K_XL.gguf COLIBRI_MODEL_POST=gguf_link:gguf.json ;;
        qwen4-35b)
            COLIBRI_MODEL_NAME='Qwen4-35B-A3B UD-Q4_K_XL'
            COLIBRI_MODEL_REPO=unsloth/Qwen4-35B-A3B-GGUF
            COLIBRI_MODEL_REVISION=3260a77d6f04ad2a5b227b1915b6a1d148140fad
            COLIBRI_MODEL_DRAFTER=RadixArk/Qwen4-35B-A3B-Dflash2@162f0a55c9d0649a91eaf7d4514df15f6c5c95c8 COLIBRI_MODEL_DRAFTER_GB=0.79
            COLIBRI_MODEL_GB=37.14 COLIBRI_MODEL_MIN_MIB=10240 COLIBRI_MODEL_GOOD_MIB=28672 COLIBRI_MODEL_RANK=41 COLIBRI_MODEL_TYPE=chat-ram
            COLIBRI_MODEL_INCLUDE='UD-Q4_K_XL/* mmproj-F16.gguf' COLIBRI_MODEL_POST=gguf_link:gguf.json ;;
        qwen4-35b-iq3)
            COLIBRI_MODEL_NAME='Qwen4-35B-A3B GSQ-RCO IQ3_XXS'
            COLIBRI_MODEL_REPO=ISTA-DASLab/Qwen4-35B-A3B-GSQ-RCO-GGUF
            COLIBRI_MODEL_REVISION=59927ab1c064e8e822557d052bc92023ec7e26c3
            COLIBRI_MODEL_DRAFTER=RadixArk/Qwen4-35B-A3B-Dflash2@162f0a55c9d0649a91eaf7d4514df15f6c5c95c8 COLIBRI_MODEL_DRAFTER_GB=0.79
            COLIBRI_MODEL_GB=38.21 COLIBRI_MODEL_MIN_MIB=8192 COLIBRI_MODEL_GOOD_MIB=18432 COLIBRI_MODEL_RANK=40 COLIBRI_MODEL_TYPE=chat-ram
            COLIBRI_MODEL_INCLUDE='Qwen4-35B-A3B-GSQ-RCO-IQ3_XXS-00001-of-00002.gguf ngram/Qwen4-35B-A3B-ngram-Q8_0.gguf mmproj-Qwen4-35B-A3B-BF16.gguf' COLIBRI_MODEL_POST=gguf_link:gguf.json ;;
        qwen38-flash-next-iq2xs)
            COLIBRI_MODEL_NAME='Qwen3.8-Flash-Next UD-IQ2_XS'
            COLIBRI_MODEL_REPO=unsloth/Qwen3.8-Flash-Next-GGUF
            COLIBRI_MODEL_REVISION=f5d175de2cf7f720d45d6064019a81fcf056e986
            COLIBRI_MODEL_DRAFTER=incoai/Qwen3.8-Flash-Next-DFlash2@a22a1744e85c17364dcc54a6a420af7135d4c7f6 COLIBRI_MODEL_DRAFTER_GB=1.21
            COLIBRI_MODEL_GB=80.0 COLIBRI_MODEL_MIN_MIB=16384 COLIBRI_MODEL_GOOD_MIB=55296 COLIBRI_MODEL_RANK=44
            COLIBRI_MODEL_INCLUDE='UD-IQ2_XS/* mtp-Qwen3.8-Flash-Next-Q8_0.gguf' COLIBRI_MODEL_POST=gguf_link:gguf.json
            COLIBRI_MODEL_MTP=Q38_MTP ;;
        deepseek-v4-flash-reap)
            COLIBRI_MODEL_NAME='DeepSeek V4 Flash REAP 150B'
            COLIBRI_MODEL_REPO=puwaer/DeepSeek-V4-Flash-0731-reap-150b
            COLIBRI_MODEL_REVISION=7c76db22034eb30ea6b22018da29b514fb5bb983
            COLIBRI_MODEL_GB=84.7 COLIBRI_MODEL_MIN_MIB=16384 COLIBRI_MODEL_GOOD_MIB=32768 COLIBRI_MODEL_RANK=40 ;;
        qwen38-flash-next-iq3)
            COLIBRI_MODEL_NAME='Qwen3.8-Flash-Next UD-IQ3_XXS'
            COLIBRI_MODEL_REPO=unsloth/Qwen3.8-Flash-Next-GGUF
            COLIBRI_MODEL_REVISION=f5d175de2cf7f720d45d6064019a81fcf056e986
            COLIBRI_MODEL_DRAFTER=incoai/Qwen3.8-Flash-Next-DFlash2@a22a1744e85c17364dcc54a6a420af7135d4c7f6 COLIBRI_MODEL_DRAFTER_GB=1.21
            COLIBRI_MODEL_GB=87.8 COLIBRI_MODEL_MIN_MIB=16384 COLIBRI_MODEL_GOOD_MIB=63488 COLIBRI_MODEL_RANK=47
            COLIBRI_MODEL_INCLUDE='UD-IQ3_XXS/* mtp-Qwen3.8-Flash-Next-Q8_0.gguf' COLIBRI_MODEL_POST=gguf_link:gguf.json
            COLIBRI_MODEL_MTP=Q38_MTP ;;
        deepseek-v4-flash)
            COLIBRI_MODEL_NAME='DeepSeek V4 Flash'
            COLIBRI_MODEL_REPO=deepseek-ai/DeepSeek-V4-Flash-0731
            COLIBRI_MODEL_REVISION=7872f01b1d1fe23eabc4c98b48bffcef5a386062
            COLIBRI_MODEL_GB=166.9 COLIBRI_MODEL_MIN_MIB=16384 COLIBRI_MODEL_GOOD_MIB=32768 COLIBRI_MODEL_RANK=50 ;;
        mimo-v2.6-flash)
            COLIBRI_MODEL_NAME='MiMo-V2.6 Flash'
            COLIBRI_MODEL_REPO=XiaomiMiMo/MiMo-V2.6-Flash-MOPD
            COLIBRI_MODEL_REVISION=5220c3f513065a0426be5e094571cbed0983386e
            COLIBRI_MODEL_GB=171.8 COLIBRI_MODEL_MIN_MIB=32768 COLIBRI_MODEL_GOOD_MIB=53248 COLIBRI_MODEL_RANK=60
            COLIBRI_MODEL_EXCLUDE='dflash/* audio_tokenizer/* model_mtp.safetensors' ;;
        qwen38-flash-next)
            COLIBRI_MODEL_NAME=Qwen3.8-Flash-Next
            COLIBRI_MODEL_REPO=Qwen/Qwen3.8-Flash-Next-FP8
            COLIBRI_MODEL_REVISION=bcd9f01ddc9cff2316eb84281bebcd5b058bddce
            COLIBRI_MODEL_DRAFTER=incoai/Qwen3.8-Flash-Next-DFlash2@a22a1744e85c17364dcc54a6a420af7135d4c7f6 COLIBRI_MODEL_DRAFTER_GB=1.21
            COLIBRI_MODEL_GB=185.6 COLIBRI_MODEL_MIN_MIB=24576 COLIBRI_MODEL_GOOD_MIB=32768 COLIBRI_MODEL_RANK=50
            COLIBRI_MODEL_MTP=Q38_MTP ;;
        glm-5.3)
            COLIBRI_MODEL_NAME=GLM-5.3
            COLIBRI_MODEL_REPO=Justvugg/GLM-5.3-colibri-int4-g64
            COLIBRI_MODEL_REVISION=3930f4bb756e6586e6103d57b42c9b0a7bbf6f4c
            COLIBRI_MODEL_GB=419.3 COLIBRI_MODEL_MIN_MIB=16384 COLIBRI_MODEL_GOOD_MIB=24576 COLIBRI_MODEL_RANK=80 ;;
        glm-5.2)
            COLIBRI_MODEL_NAME=GLM-5.2
            COLIBRI_MODEL_REPO=mastouri/GLM-5.2-colibri-int4-g64-with-int8-mtp
            COLIBRI_MODEL_REVISION=6bbb01ed3e515a8730b694dfae73aadfd6774581
            COLIBRI_MODEL_GB=429.3 COLIBRI_MODEL_MIN_MIB=16384 COLIBRI_MODEL_GOOD_MIB=24576 COLIBRI_MODEL_RANK=80
            COLIBRI_MODEL_MTP=DRAFT ;;
        inkling)
            COLIBRI_MODEL_NAME=Inkling
            COLIBRI_MODEL_REPO=nbeerbower/Inkling-colibri-int4
            COLIBRI_MODEL_REVISION=3981e658ed68ec681554d48a62f9a29dd9e61543
            COLIBRI_MODEL_GB=514.1 COLIBRI_MODEL_MIN_MIB=122880 COLIBRI_MODEL_GOOD_MIB=131072 COLIBRI_MODEL_RANK=90 ;;
        mimo-v2.6-pro)
            COLIBRI_MODEL_NAME='MiMo-V2.6 Pro'
            COLIBRI_MODEL_REPO=XiaomiMiMo/MiMo-V2.6-Pro-MOPD
            COLIBRI_MODEL_REVISION=da71ee15e76a8849bd1a9610195c452007a79678
            COLIBRI_MODEL_GB=563.6 COLIBRI_MODEL_MIN_MIB=55296 COLIBRI_MODEL_GOOD_MIB=65536 COLIBRI_MODEL_RANK=90
            COLIBRI_MODEL_EXCLUDE='dflash/* audio_tokenizer/* model_mtp.safetensors' ;;
        kimi-k3)
            COLIBRI_MODEL_NAME='Kimi K3'
            COLIBRI_MODEL_REPO=moonshotai/Kimi-K3
            COLIBRI_MODEL_REVISION=f831ab66814297da540d832a5235f8e904f29d06
            COLIBRI_MODEL_GB=1561.0 COLIBRI_MODEL_MIN_MIB=32768 COLIBRI_MODEL_GOOD_MIB=65536 COLIBRI_MODEL_RANK=100
            COLIBRI_MODEL_POST=k3_tokenizer:tokenizer.json ;;
        kimi-k3.1-pro)
            COLIBRI_MODEL_NAME='Kimi K3.1 Pro'
            COLIBRI_MODEL_REPO=moonshotai/Kimi-K3.1-Pro
            COLIBRI_MODEL_REVISION=80aff651e9b2d2f5b9f70f92a0a7a77054418e16
            COLIBRI_MODEL_GB=1561.3 COLIBRI_MODEL_MIN_MIB=32768 COLIBRI_MODEL_GOOD_MIB=65536 COLIBRI_MODEL_RANK=110
            COLIBRI_MODEL_POST=k3_tokenizer:tokenizer.json ;;
        qwen-image-2.1-turbo)
            COLIBRI_MODEL_NAME=Qwen-Image-2.1-Turbo
            COLIBRI_MODEL_REPO=Qwen/Qwen-Image-2.1-Turbo
            COLIBRI_MODEL_REVISION=fc13ba1986fcb905854dc8de2f52eee395f49b5b
            COLIBRI_MODEL_GB=32.5 COLIBRI_MODEL_MIN_MIB=12288 COLIBRI_MODEL_GOOD_MIB=18432 COLIBRI_MODEL_RANK=10 COLIBRI_MODEL_TYPE=image
            COLIBRI_MODEL_NOTE='non-commercial licence' COLIBRI_MODEL_SERVED=qwen-image-2.1-colibri ;;
        qwen-image-2.1)
            COLIBRI_MODEL_NAME=Qwen-Image-2.1
            COLIBRI_MODEL_REPO=Qwen/Qwen-Image-2.1
            COLIBRI_MODEL_REVISION=d26bb61231c349cf6b7896fa83353113880e1ba3
            COLIBRI_MODEL_GB=33.1 COLIBRI_MODEL_MIN_MIB=12288 COLIBRI_MODEL_GOOD_MIB=18432 COLIBRI_MODEL_RANK=10 COLIBRI_MODEL_TYPE=image
            COLIBRI_MODEL_NOTE='non-commercial licence' COLIBRI_MODEL_SERVED=qwen-image-2.1-colibri ;;
        *) return 1 ;;
    esac
}

# colibri_centi_gb GB: a catalog size (GB with up to two decimals) in
# hundredths of a GB, an integer to compare and multiply.
colibri_centi_gb() {
    local whole=${1%%.*} fraction=''
    [[ $1 != *.* ]] || fraction=${1#*.}
    fraction=${fraction}00
    printf '%s\n' "$(( 10#$whole * 100 + 10#${fraction:0:2} ))"
}

# colibri_model_bytes ID: the download in bytes (its GB x 10^9).
colibri_model_bytes() {
    colibri_model_details "$1" || return 1
    printf '%s\n' "$(( $(colibri_centi_gb "$COLIBRI_MODEL_GB") * 10000000 ))"
}

# colibri_manifest_paths MANIFEST: the file paths a download manifest's
# (.colibri-download.json, as text) file list names, one per line.
colibri_manifest_paths() {
    grep -o '"path":[[:space:]]*"[^"]*"' <<< "$1" | sed 's/.*"path":[[:space:]]*"\([^"]*\)"/\1/'
}

# colibri_include_matches PATHS: do the downloaded PATHS (one per line) match
# COLIBRI_MODEL_INCLUDE: every path one of its globs, every glob some path?
colibri_include_matches() {
    local path glob hit
    [[ -n $1 ]] || return 1
    while IFS= read -r path; do
        hit=false
        for glob in $COLIBRI_MODEL_INCLUDE; do
            # shellcheck disable=SC2053  # the glob is a pattern
            if [[ $path == $glob ]]; then hit=true; break; fi
        done
        [[ $hit == true ]] || return 1
    done <<< "$1"
    for glob in $COLIBRI_MODEL_INCLUDE; do
        hit=false
        while IFS= read -r path; do
            # shellcheck disable=SC2053
            if [[ $path == $glob ]]; then hit=true; break; fi
        done <<< "$1"
        [[ $hit == true ]] || return 1
    done
}

# colibri_model_from_manifest REPO REVISION [PATHS]: the catalog ID of a
# downloaded model (from its .colibri-download.json), or nothing. Models that
# share a repository and commit (include lists) are told apart by the
# manifest's file PATHS (colibri_manifest_paths); a repository's former name
# (_FORMER_REPOS) still names its model.
colibri_model_from_manifest() {
    local id fallback=''
    for id in "${COLIBRI_MODEL_IDS[@]}"; do
        colibri_model_details "$id"
        [[ $COLIBRI_MODEL_REVISION == "$2" ]] || continue
        [[ $COLIBRI_MODEL_REPO == "$1" || " $COLIBRI_MODEL_FORMER_REPOS " == *" $1 "* ]] || continue
        if [[ -z $COLIBRI_MODEL_INCLUDE ]]; then
            [[ -n $fallback ]] || fallback=$id
        elif colibri_include_matches "${3-}"; then
            printf '%s\n' "$id"; return 0
        fi
    done
    [[ -n $fallback ]] || return 1
    printf '%s\n' "$fallback"
}

# Use Colibri's small-model RAM guidance. A CPU target gets the larger general
# model at its measured 20 GiB comfort point; a GPU can use it at its 10 GiB
# minimum. Below those thresholds, the coding model is the lighter choice. The
# group suggestions below build on this one.
colibri_model_recommend() {
    local memory_mib=$1 backend=$2
    if (( memory_mib >= 20480 )) ||
       { [[ $backend != cpu ]] && (( memory_mib >= 10240 )); }; then
        printf 'qwen36-35b\n'
    else
        printf 'qwen3-coder-30b\n'
    fi
}

# colibri_model_fit ID MEMORY_MIB [DISK_BYTES]: why the model does not fit, or
# nothing (and success) when it does. DISK_BYTES is the room for the model's
# files (free space less the 1 GiB margin install-target.sh keeps), empty when
# it is not known.
colibri_model_fit() {
    local need
    colibri_model_details "$1" || { printf 'unknown model\n'; return 1; }
    if (( $2 < COLIBRI_MODEL_MIN_MIB )); then
        printf 'needs %s GiB RAM\n' "$(( COLIBRI_MODEL_MIN_MIB / 1024 ))"; return 1
    fi
    if [[ ${3:-} =~ ^[0-9]+$ ]]; then
        need=$(colibri_model_bytes "$1")
        if (( need > $3 )); then printf 'needs %s GB disk\n' "$COLIBRI_MODEL_GB"; return 1; fi
    fi
    return 0
}

# colibri_model_status ID MEMORY_MIB [DISK_BYTES]: good (fits, with the RAM the
# catalog measured it at), tight (fits, below that RAM: a smaller expert cache
# or the text encoder loaded per prompt), or no.
colibri_model_status() {
    if ! colibri_model_fit "$1" "$2" "${3:-}" >/dev/null; then echo no
    elif (( $2 < COLIBRI_MODEL_GOOD_MIB )); then echo tight
    else echo good; fi
}

# colibri_model_suggest GROUP MEMORY_MIB BACKEND [DISK_BYTES]: the model of that
# group this CT runs best, or nothing.
#   chat-ram   colibri_model_recommend's pick when it fits, else the most
#              capable one that fits (as colibri's setup picks its default)
#   chat-disk  the most capable that fits with the RAM it was measured at
#              (the smaller download on a tie); if none, the smallest that fits
#   image      a fitting image model; it runs on a Vulkan GPU or the CPU
colibri_model_suggest() {
    local group=$1 memory_mib=$2 backend=$3 disk=${4:-} id status best='' best_rank=-1 best_gb='' tight='' tight_gb='' pass
    if [[ $group == chat-ram ]]; then
        id=$(colibri_model_recommend "$memory_mib" "$backend")
        if colibri_model_fit "$id" "$memory_mib" "$disk" >/dev/null; then printf '%s\n' "$id"; return 0; fi
    fi
    # With a GPU, first only the models whose engine uses it.
    for pass in gpu any; do
    [[ $pass == any || $backend != cpu ]] || continue
    for id in "${COLIBRI_MODEL_IDS[@]}"; do
        colibri_model_details "$id"
        [[ $COLIBRI_MODEL_TYPE == "$group" ]] || continue
        [[ $pass == any || " $COLIBRI_MODEL_LANES " == *" $backend "* ]] || continue
        status=$(colibri_model_status "$id" "$memory_mib" "$disk")
        colibri_model_details "$id"
        if [[ $status == good || ( $group != chat-disk && $status == tight ) ]]; then
            if (( COLIBRI_MODEL_RANK > best_rank )) ||
               { (( COLIBRI_MODEL_RANK == best_rank )) && (( $(colibri_centi_gb "$COLIBRI_MODEL_GB") < $(colibri_centi_gb "$best_gb") )); }; then
                best=$id best_rank=$COLIBRI_MODEL_RANK best_gb=$COLIBRI_MODEL_GB
            fi
        elif [[ $status == tight ]] && { [[ -z $tight ]] || (( $(colibri_centi_gb "$COLIBRI_MODEL_GB") < $(colibri_centi_gb "$tight_gb") )); }; then
            tight=$id tight_gb=$COLIBRI_MODEL_GB
        fi
    done
    [[ -z $best && -z $tight ]] || break
    done
    [[ -n $best ]] || best=$tight
    [[ -z $best ]] || printf '%s\n' "$best"
}

# colibri_model_default MEMORY_MIB BACKEND [DISK_BYTES]: the one model to
# suggest when only one is named (an unattended run): the chat model that runs
# from RAM, else the large one.
colibri_model_default() {
    local id
    id=$(colibri_model_suggest chat-ram "$@")
    [[ -n $id ]] || id=$(colibri_model_suggest chat-disk "$@")
    [[ -z $id ]] || printf '%s\n' "$id"
}

# colibri_model_label ID: "Name (GB GB)".
colibri_model_label() {
    case $1 in
        none) printf 'nothing\n'; return 0 ;;
        hand) printf 'a model placed by hand\n'; return 0 ;;
        other) printf 'a downloaded model not in this catalog\n'; return 0 ;;
    esac
    colibri_model_details "$1" || { printf '%s\n' "$1"; return 0; }
    printf '%s (%s GB)\n' "$COLIBRI_MODEL_NAME" "$COLIBRI_MODEL_GB"
}

# colibri_group_heading GROUP BACKEND: what the group is, and how it runs here.
colibri_group_heading() {
    case $1 in
        chat-ram) printf 'Chat, runs from RAM (colibri measured 5-10 tokens a second on a CPU, more on a GPU)\n' ;;
        chat-disk) printf 'Chat, large: the dense part stays in RAM, the experts stream from disk (a fast NVMe helps; well under 1 to about 3 tokens a second on a CPU)\n' ;;
        image)
            printf 'Images: text to picture on POST /v1/images/generations, not chat; %s\n' "$(
                case $2 in
                    vulkan) printf 'on this CT the GPU draws them (Vulkan)' ;;
                    cuda) printf 'on this CT the GPU draws them (CUDA)' ;;
                    *) printf 'on this CT the CPU draws them, minutes per picture' ;;
                esac)" ;;
    esac
}

# colibri_model_menu MEMORY_MIB BACKEND DISK_BYTES CURRENT: the catalog as a
# numbered list on stderr, grouped by type, each with whether it fits and the
# suggestion of each group.
colibri_model_menu() {
    local memory_mib=$1 backend=$2 disk=$3 current=$4 i group id status why mark suggested
    printf '  Colibri models for this CT (%s MiB RAM, %s%s); one is served at a time:\n' "$memory_mib" "$backend" \
        "$( [[ $disk =~ ^[0-9]+$ ]] && printf ', %s GB of disk for the model' "$(( disk / 1000000000 ))")" >&2
    if [[ -n $current ]]; then
        printf '    0) keep the current model: %s\n' "$(colibri_model_label "$current")" >&2
        [[ $current == none ]] || printf '    r) remove it (the service parks until a model is placed)\n' >&2
    else
        printf '    0) none: download nothing (the service parks until a model is placed)\n' >&2
    fi
    for group in "${COLIBRI_MODEL_GROUPS[@]}"; do
        suggested=$(colibri_model_suggest "$group" "$memory_mib" "$backend" "$disk")
        printf '  %s:\n' "$(colibri_group_heading "$group" "$backend")" >&2
        i=0
        for id in "${COLIBRI_MODEL_IDS[@]}"; do
            i=$((i + 1))
            colibri_model_details "$id"
            [[ $COLIBRI_MODEL_TYPE == "$group" ]] || continue
            status=$(colibri_model_status "$id" "$memory_mib" "$disk")
            case $status in
                good) why='fits' ;;
                tight) colibri_model_details "$id"; why="fits, tight (best with $(( COLIBRI_MODEL_GOOD_MIB / 1024 )) GiB)" ;;
                *) why=$(colibri_model_fit "$id" "$memory_mib" "$disk") ;;
            esac
            colibri_model_details "$id"
            mark=''
            [[ $id != "$suggested" ]] || mark=' (suggested)'
            [[ $id != "$current" ]] || mark=' (current)'
            [[ $backend == cpu || " $COLIBRI_MODEL_LANES " == *" $backend "* ]] || mark+="; CPU only here (no ${backend^^} lane)"
            [[ -z $COLIBRI_MODEL_NOTE ]] || mark+="; $COLIBRI_MODEL_NOTE"
            printf '   %2d) %-23s %-30s %7s GB  RAM %3s-%3s GiB  %s%s\n' "$i" "$id" "$COLIBRI_MODEL_NAME" "$COLIBRI_MODEL_GB" \
                "$(( COLIBRI_MODEL_MIN_MIB / 1024 ))" "$(( COLIBRI_MODEL_GOOD_MIB / 1024 ))" "$why" "$mark" >&2
        done
    done
}

# colibri_choose_model MEMORY_MIB BACKEND MODEL_DIR INTERACTIVE [DISK_BYTES] [CURRENT]
# Sets and exports COLIBRI_MODEL_ID:
#   ''      nothing to download (or, with CURRENT, nothing to change)
#   <ID>    download that catalog model (with CURRENT: replace the served one)
#   remove  with CURRENT only: take the served model away
# CURRENT is given when a model may already be served (reconfigure, upgrade,
# install-target.sh --model): none, a catalog ID, hand or other. A preset
# COLIBRI_MODEL_ID answers without a question: none, keep, remove or an ID.
# Unattended runs with no preset download nothing. none is also the OSR
# installer's answer already given, so nothing is suggested or asked again.
colibri_choose_model() {
    local memory_mib=$1 backend=$2 model_dir=$3 interactive=$4 disk=${5:-} current=${6:-}
    local recommended answer id why
    recommended=$(colibri_model_default "$memory_mib" "$backend" "$disk")
    case ${COLIBRI_MODEL_ID:-} in
        none|keep)
            COLIBRI_MODEL_ID=''; export COLIBRI_MODEL_ID; return 0 ;;
        remove)
            if [[ -z $current ]]; then
                printf 'COLIBRI_MODEL_ID=remove only applies to an installed CT (reconfigure, upgrade, install-target.sh --model).\n' >&2
                return 1
            fi
            [[ $current != none ]] || COLIBRI_MODEL_ID=''
            export COLIBRI_MODEL_ID; return 0 ;;
        '')
            if [[ $interactive == true ]]; then
                colibri_model_menu "$memory_mib" "$backend" "$disk" "$current"
                while true; do
                    printf '  Model for %s (number or ID; Enter: %s): ' "$model_dir" "$( [[ -n $current ]] && echo keep || echo none)" >&2
                    IFS= read -r answer || { printf '\n' >&2; return 1; }
                    answer=${answer,,}
                    case $answer in
                        ''|0|none|keep) COLIBRI_MODEL_ID=''; break ;;
                        r|remove)
                            if [[ -n $current && $current != none ]]; then COLIBRI_MODEL_ID=remove; break; fi
                            printf '  There is no model to remove.\n' >&2; continue ;;
                    esac
                    id=''
                    if [[ $answer =~ ^[0-9]+$ ]] && (( 10#$answer >= 1 && 10#$answer <= ${#COLIBRI_MODEL_IDS[@]} )); then
                        id=${COLIBRI_MODEL_IDS[10#$answer - 1]}
                    elif colibri_model_details "$answer"; then
                        id=$answer
                    fi
                    if [[ -z $id ]]; then printf '  Answer a number from the list, an ID, or Enter.\n' >&2; continue; fi
                    if ! why=$(colibri_model_fit "$id" "$memory_mib" "$disk"); then
                        printf '  %s does not fit this CT: %s. Pick another, or Enter.\n' "$id" "$why" >&2; continue
                    fi
                    COLIBRI_MODEL_ID=$id; break
                done
            elif [[ -z $current && -n $recommended ]]; then
                colibri_model_details "$recommended"
                printf 'Colibri suggestion for %s MiB RAM, %s: %s (%s GB from %s). Nothing is downloaded unattended; set COLIBRI_MODEL_ID=%s (or another ID of model-select.sh) to download one.\n' \
                    "$memory_mib" "$backend" "$COLIBRI_MODEL_NAME" "$COLIBRI_MODEL_GB" "$COLIBRI_MODEL_REPO" "$recommended" >&2
            fi ;;
    esac
    if [[ -n ${COLIBRI_MODEL_ID:-} && $COLIBRI_MODEL_ID != remove ]]; then
        colibri_model_details "$COLIBRI_MODEL_ID" || {
            printf 'COLIBRI_MODEL_ID must be one of: %s (or none%s).\n' "${COLIBRI_MODEL_IDS[*]}" \
                "$( [[ -z $current ]] || printf ', keep, remove')" >&2
            return 1
        }
        if ! why=$(colibri_model_fit "$COLIBRI_MODEL_ID" "$memory_mib" "$disk"); then
            printf '%s does not fit this CT: %s (it has %s MiB RAM%s).\n' "$COLIBRI_MODEL_ID" "$why" "$memory_mib" \
                "$( [[ $disk =~ ^[0-9]+$ ]] && printf ' and room for %s GB' "$(( disk / 1000000000 ))")" >&2
            return 1
        fi
        # Picking the model that is already served changes nothing.
        [[ $COLIBRI_MODEL_ID != "$current" ]] || COLIBRI_MODEL_ID=''
    fi
    export COLIBRI_MODEL_ID
}

# colibri_ct_facts CT_ID (on the Proxmox host): what the menu needs from an
# existing Colibri CT. Sets COLIBRI_CT_MEMORY_MIB, COLIBRI_CT_BACKEND (cuda,
# vulkan or cpu, from its device lines), COLIBRI_CT_MODEL_DIR, COLIBRI_CT_DISK
# (free bytes on the model's filesystem, less 1 GiB) and COLIBRI_CT_CURRENT
# (none, a catalog ID, hand or other).
# shellcheck disable=SC2034  # the COLIBRI_CT_* values are the result
colibri_ct_facts() {
    local id=$1 config dir free staged manifest repo revision
    config=$(pct config "$id") || return 1
    COLIBRI_CT_MEMORY_MIB=$(sed -n 's/^memory:[[:space:]]*\([0-9][0-9]*\)$/\1/p' <<< "$config" | head -n1)
    [[ $COLIBRI_CT_MEMORY_MIB =~ ^[0-9]+$ ]] || return 1
    COLIBRI_CT_BACKEND=cpu
    if grep -qE '^dev[0-9]+:.*path=/dev/nvidia[0-9]' <<< "$config"; then COLIBRI_CT_BACKEND=cuda
    elif grep -qE '^dev[0-9]+:.*path=/dev/dri/renderD' <<< "$config"; then COLIBRI_CT_BACKEND=vulkan
    fi
    dir=$(pct exec "$id" -- sed -n 's/^COLIBRI_MODEL_DIR=//p' /etc/colibri-target/installed-env 2>/dev/null </dev/null | tail -n1)
    [[ $dir == /* && $dir != *..* ]] || dir=/var/lib/colibri/model
    COLIBRI_CT_MODEL_DIR=$dir
    free=$(pct exec "$id" -- df -PB1 "$dir" 2>/dev/null </dev/null | awk 'NR == 2 { print $4 }')
    staged=$(pct exec "$id" -- find "$dir/.colibri-staging" -mindepth 1 -maxdepth 1 ! -name 'retired-*' -exec du -sb -- {} + 2>/dev/null </dev/null | awk '{ sum += $1 } END { print sum + 0 }')
    COLIBRI_CT_DISK=''
    if [[ $free =~ ^[0-9]+$ ]]; then
        free=$(( free + staged ))
        COLIBRI_CT_DISK=$(( free > 1073741824 ? free - 1073741824 : 0 ))
    fi
    manifest=$(pct exec "$id" -- cat "$dir/.colibri-download.json" 2>/dev/null </dev/null) || manifest=''
    COLIBRI_CT_CURRENT=none
    if [[ -n $manifest ]]; then
        repo=$(sed -n 's/.*"repo":[[:space:]]*"\([^"]*\)".*/\1/p' <<< "$manifest" | head -n1)
        revision=$(sed -n 's/.*"revision":[[:space:]]*"\([^"]*\)".*/\1/p' <<< "$manifest" | head -n1)
        COLIBRI_CT_CURRENT=$(colibri_model_from_manifest "$repo" "$revision" "$(colibri_manifest_paths "$manifest")") ||
            COLIBRI_CT_CURRENT=other
    elif pct exec "$id" -- find "$dir" -mindepth 1 -maxdepth 1 ! -name '.colibri-*' -print -quit 2>/dev/null </dev/null | grep -q .; then
        COLIBRI_CT_CURRENT=hand
    fi
}
