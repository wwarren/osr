"""Source dates: parse what a source claims, or say that it is unknown."""

import re
from datetime import datetime, timezone
from email.utils import parsedate_to_datetime

from .db import now

GIT, DOCUMENT, HTML, HTTP, MTIME = (
    "git_history", "document_metadata", "html_metadata", "http_header", "filesystem_mtime")
PDF_DATE = re.compile(r"^D:(\d{4})(\d\d)?(\d\d)?(\d\d)?(\d\d)?(\d\d)?(?:Z.*|([+-])(\d\d)'?(\d\d)?'?)?$")


def valid(stamp):
    """STAMP as integer Unix seconds, or None when no source could mean it."""
    try:
        stamp = int(stamp)
    except (TypeError, ValueError, OverflowError):
        return None
    # A day of slack for clocks and time zones; later than that is an error in
    # the source, not a date.
    return stamp if 0 < stamp <= now() + 86400 else None


def _stamp(moment):
    if moment.tzinfo is None:
        moment = moment.replace(tzinfo=timezone.utc)
    return valid(moment.timestamp())


def parse(text):
    """Unix seconds from an ISO 8601, PDF or HTTP date, or None."""
    text = str(text or "").strip()
    if not text or len(text) > 100:
        return None
    match = PDF_DATE.match(text)
    try:
        if match:
            year, *rest = match.groups()[:6]
            parts = [int(year)] + [int(p) if p else d for p, d in zip(rest, (1, 1, 0, 0, 0), strict=True)]
            zone = ""
            if match.group(7):
                zone = f"{match.group(7)}{match.group(8)}:{match.group(9) or '00'}"
            return _stamp(datetime.fromisoformat(datetime(*parts).isoformat() + (zone or "+00:00")))
        return _stamp(datetime.fromisoformat(text))
    except (ValueError, OverflowError):
        pass
    try:
        return _stamp(parsedate_to_datetime(text))
    except (ValueError, TypeError, OverflowError, IndexError):
        return None


def choose(*candidates):
    """The first (stamp, kind) with a usable stamp, or (None, None)."""
    for stamp, kind in candidates:
        stamp = valid(stamp) if stamp is not None else None
        if stamp is not None:
            return stamp, kind
    return None, None
