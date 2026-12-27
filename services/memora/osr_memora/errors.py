"""Errors that reach a caller. The message is shown; the cause is only logged."""

import traceback


class MemoraError(Exception):
    def __init__(self, status, code, message):
        super().__init__(message)
        self.status = status
        self.code = code
        self.message = message


def bad_request(message):
    return MemoraError(400, "invalid_request", message)


class Transient(Exception):
    """A failure worth retrying: a model server that is down or busy."""


class Permanent(Exception):
    """A failure that a retry cannot fix. Its text is shown to the caller, so
    it never quotes a memory."""


def trace(exc):
    """Where EXC happened and its type, without its message: that can quote
    the text being remembered."""
    return "".join(traceback.format_tb(exc.__traceback__)) + type(exc).__name__
