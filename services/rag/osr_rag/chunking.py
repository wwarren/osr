"""Split extracted text by structure, then by a token budget."""

import re
from dataclasses import dataclass

CHUNKER_REVISION = 1
_WORD = re.compile(r"[A-Za-z]+|\s+|.", re.S)
_HEADING = re.compile(r"^(#{1,6})\s+(.+?)\s*#*\s*$")
_FENCE = re.compile(r"^\s{0,3}(```+|~~~+)")


def _cost(piece):
    if piece.isspace():
        return 0
    return (len(piece) + 3) // 4 if piece.isascii() and piece.isalpha() else 1


def count_tokens(text):
    """An estimate that needs no tokenizer and errs high: digits, punctuation
    and non-Latin characters count one each, Latin words one per four letters."""
    return sum(_cost(m.group()) for m in _WORD.finditer(text))


def truncate_tokens(text, limit):
    total = 0
    for match in _WORD.finditer(text):
        total += _cost(match.group())
        if total > limit:
            return text[:match.start()]
    return text


@dataclass
class Chunk:
    start: int
    end: int
    section: str | None
    tokens: int


def _units(text, markdown):
    """(start, end, section, is_heading) for every paragraph or fenced block."""
    units, trail = [], []
    start, fence, position = None, None, 0
    section = None

    def close(end):
        nonlocal start
        if start is not None and text[start:end].strip():
            units.append((start, end, section, False))
        start = None

    for line in text.splitlines(keepends=True):
        bare = line.rstrip("\n")
        mark = _FENCE.match(bare) if markdown else None
        heading = _HEADING.match(bare) if markdown and not fence else None
        if fence:
            if mark and mark.group(1).startswith(fence):
                fence = None
        elif mark:
            fence = mark.group(1)
            if start is None:
                start = position
        elif heading:
            close(position)
            level = len(heading.group(1))
            trail[:] = [t for t in trail if t[0] < level] + [(level, heading.group(2).strip()[:200])]
            section = " > ".join(t[1] for t in trail)
            units.append((position, position + len(line), section, True))
        elif not bare.strip():
            close(position)
        elif start is None:
            start = position
        position += len(line)
    close(position)
    return units


def sections(text, markdown):
    """[{section, start, end}]: where each heading's own text lies."""
    out = []
    for start, end, section, _ in _units(text, markdown):
        if section is None:
            continue
        if out and out[-1]["section"] == section and not text[out[-1]["end"]:start].strip():
            out[-1]["end"] = end
        else:
            out.append({"section": section, "start": start, "end": end})
    return out


def _split_long(text, start, end, limit):
    """A block over the budget, by lines, and a line over it by size."""
    pieces, position = [], start
    for line in text[start:end].splitlines(keepends=True):
        rest = line
        while rest:
            head = truncate_tokens(rest, limit) or rest[:1]
            pieces.append((position, position + len(head)))
            position += len(head)
            rest = rest[len(head):]
    return pieces


def chunk(text, markdown, target=700, maximum=1000, overlap=100):
    """Chunks of at most MAXIMUM estimated tokens. A chunk never crosses into
    another section; neighbours in one section share up to OVERLAP tokens."""
    pieces = []                       # (start, end, section, heading, tokens)
    for start, end, section, heading in _units(text, markdown):
        size = count_tokens(text[start:end])
        if size <= maximum:
            pieces.append((start, end, section, heading, size))
        else:
            # Lines, so that a long code block is cut between lines and the
            # overlap repeats whole ones.
            for a, b in _split_long(text, start, end, target):
                pieces.append((a, b, section, heading, count_tokens(text[a:b])))
    chunks, current, size = [], [], 0

    def emit():
        if any(not piece[3] for piece in current):
            start, end = current[0][0], current[-1][1]
            body = text[start:end]
            start += len(body) - len(body.lstrip("\n"))
            end -= len(body) - len(body.rstrip())
            chunks.append(Chunk(start, end, current[0][2], count_tokens(text[start:end])))

    for piece in pieces:
        if current and current[-1][2] != piece[2]:
            emit()
            current, size = [], 0
        elif current and size + piece[4] > target:
            emit()
            tail, kept = [], 0
            for old in reversed(current):
                if kept + old[4] > overlap or kept + old[4] + piece[4] > maximum:
                    break
                tail.insert(0, old)
                kept += old[4]
            current, size = tail, kept
        current.append(piece)
        size += piece[4]
    if current:
        emit()
    return chunks
