#!/usr/bin/env bash
# Shared by install-target.sh and llama-server-launch.sh.
# Speculative decoding (llama-server --spec-type, --spec-draft-model).
valid_llama_mtp() { [[ $1 =~ ^(auto|on|off)$ ]]; }
valid_llama_drafter() { [[ $1 =~ ^(auto|mtp|draft)$ ]]; }

# gguf_spec_kind FILE: how llama-server would draft with FILE, read the way its
# common_speculative_types_from_gguf does: mtp (an MTP layer:
# blk.<last block>.nextn.eh_proj.weight, in any split of a split GGUF), dflash
# (a DFlash or DSpark drafter: architecture dflash), plain (any other model),
# or nothing when FILE is not a readable GGUF. Headers only; GGUF_PYTHON
# overrides the interpreter.
gguf_spec_kind() {
    "${GGUF_PYTHON:-python3}" -I - "$1" 2>/dev/null <<'GGUF'
import re, struct, sys
from pathlib import Path
SIZE = {0: 1, 1: 1, 2: 2, 3: 2, 4: 4, 5: 4, 6: 4, 7: 1, 10: 8, 11: 8, 12: 8}
def text(f):
    n, = struct.unpack("<Q", f.read(8))
    return f.read(n).decode("utf-8", "replace")
def skip(f, kind):
    if kind in SIZE:
        f.seek(SIZE[kind], 1)
    elif kind == 8:
        text(f)
    elif kind == 9:
        inner, = struct.unpack("<I", f.read(4)); count, = struct.unpack("<Q", f.read(8))
        if inner in SIZE:
            f.seek(SIZE[inner] * count, 1)
        else:
            for _ in range(count):
                skip(f, inner)
    else:
        raise ValueError(kind)
def scan(path):
    with open(path, "rb") as f:
        if f.read(4) != b"GGUF":
            raise ValueError("not a GGUF")
        _version, tensors, keys = struct.unpack("<IQQ", f.read(20))
        kv = {}
        for _ in range(keys):
            key = text(f); kind, = struct.unpack("<I", f.read(4))
            if kind == 8:
                kv[key] = text(f)
            elif kind in (4, 5, 10, 11):
                kv[key] = struct.unpack({4: "<I", 5: "<i", 10: "<Q", 11: "<q"}[kind], f.read(SIZE[kind]))[0]
            else:
                skip(f, kind)
        names = set()
        for _ in range(tensors):
            names.add(text(f)); dims, = struct.unpack("<I", f.read(4)); f.seek(8 * dims + 12, 1)
        return kv, names
path = Path(sys.argv[1])
kv, names = scan(path)
split = re.fullmatch(r"(.*)-(\d{5})-of-(\d{5})\.gguf", path.name)
if split:
    for i in range(1, int(split.group(3)) + 1):
        part = path.with_name(f"{split.group(1)}-{i:05d}-of-{split.group(3)}.gguf")
        if part != path and part.is_file():
            names |= scan(part)[1]
arch = kv.get("general.architecture", "")
blocks = kv.get(f"{arch}.block_count")
if arch == "dflash":
    print("dflash")
elif isinstance(blocks, int) and f"blk.{blocks - 1}.nextn.eh_proj.weight" in names:
    print("mtp")
else:
    print("plain")
GGUF
}

# llama_spec_args: llama-server's speculative-decoding flags for MODEL_PATH,
# LLAMA_MTP, LLAMA_DRAFTER and LLAMA_DRAFT_MODEL, on one line (empty: none).
# Fails, saying why on stderr, when an explicit choice cannot be met. A GGUF
# that is not there yet cannot be checked: auto then passes nothing and says
# so (the service checks it when it starts after the GGUF is staged).
llama_spec_args() {
    local main='' draft='' want=$LLAMA_DRAFTER
    [[ $LLAMA_MTP != off ]] || return 0
    if [[ -f $MODEL_PATH ]]; then main=$(gguf_spec_kind "$MODEL_PATH"); fi
    if [[ -n ${LLAMA_DRAFT_MODEL:-} ]]; then
        [[ -f $LLAMA_DRAFT_MODEL ]] || { printf 'Error: LLAMA_DRAFT_MODEL is missing: %s\n' "$LLAMA_DRAFT_MODEL" >&2; return 1; }
        draft=$(gguf_spec_kind "$LLAMA_DRAFT_MODEL")
        [[ -n $draft ]] || { printf 'Error: LLAMA_DRAFT_MODEL is not a readable GGUF: %s\n' "$LLAMA_DRAFT_MODEL" >&2; return 1; }
    fi
    if [[ $want == auto ]]; then
        if [[ $main == mtp ]]; then want=mtp
        elif [[ -n $draft ]]; then want=draft
        elif [[ ! -f $MODEL_PATH ]]; then
            if [[ $LLAMA_MTP == on ]]; then
                printf 'Error: LLAMA_MTP=on needs the GGUF to check for an MTP layer; stage %s first.\n' "$MODEL_PATH" >&2
                return 1
            fi
            printf 'Note: %s is not there yet, so its MTP layer was not checked; the service checks it when started.\n' "$MODEL_PATH" >&2
            return 0
        elif [[ $LLAMA_MTP == on ]]; then
            printf 'Error: LLAMA_MTP=on, but %s has no MTP layer and no LLAMA_DRAFT_MODEL is set.\n' "$MODEL_PATH" >&2
            return 1
        else
            return 0
        fi
    fi
    case $want in
        mtp)
            if [[ $main == mtp ]]; then printf '%s\n' '--spec-type draft-mtp'
            elif [[ $draft == mtp ]]; then printf -- '--spec-draft-model %s\n' "$LLAMA_DRAFT_MODEL"
            elif [[ ! -f $MODEL_PATH ]]; then
                printf 'Error: LLAMA_DRAFTER=mtp needs the GGUF to check for an MTP layer; stage %s first.\n' "$MODEL_PATH" >&2
                return 1
            else
                printf 'Error: LLAMA_DRAFTER=mtp, but neither %s nor LLAMA_DRAFT_MODEL has an MTP layer.\n' "$MODEL_PATH" >&2
                return 1
            fi ;;
        draft)
            [[ -n $draft ]] || { printf 'Error: LLAMA_DRAFTER=draft needs LLAMA_DRAFT_MODEL or LLAMA_DRAFT_MODEL_URL.\n' >&2; return 1; }
            # llama-server infers an MTP, DFlash or DSpark draft's type from
            # its GGUF; a plain model needs the classic draft-simple type.
            if [[ $draft == plain ]]; then
                printf -- '--spec-draft-model %s --spec-type draft-simple\n' "$LLAMA_DRAFT_MODEL"
            else
                printf -- '--spec-draft-model %s\n' "$LLAMA_DRAFT_MODEL"
            fi ;;
    esac
}
