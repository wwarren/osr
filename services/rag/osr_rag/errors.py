"""Errors that reach a caller. The message is shown; the cause is only logged."""

import traceback


class RagError(Exception):
    def __init__(self, status, code, message):
        super().__init__(message)
        self.status = status
        self.code = code
        self.message = message


def bad_request(message):
    return RagError(400, "invalid_request", message)


def not_found(what="resource"):
    # The same answer for "does not exist" and "not yours": a 403 would tell a
    # caller that another tenant's or group's document exists.
    return RagError(404, "not_found", f"No such {what}")


class Transient(Exception):
    """A job failure worth retrying: a server that is down, a network error."""


class Permanent(Exception):
    """A job failure that a retry cannot fix: an unreadable or refused document."""


def trace(exc):
    """Where EXC happened and its type, without its message: a database error's
    text can quote the row, which here is someone's document."""
    return "".join(traceback.format_tb(exc.__traceback__)) + type(exc).__name__
