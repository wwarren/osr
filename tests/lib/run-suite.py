#!/usr/bin/env python3
"""Run one test suite so that it cannot block the runner.

    run-suite.py SECONDS COMMAND [ARG...]

The suite gets no stdin and its own session. Without a controlling terminal a
prompt on /dev/tty fails too, and the whole process group can be stopped at
once. Exits with the suite's status, or 124 when it ran longer than SECONDS.
"""

import os
import signal
import subprocess
import sys


def signal_group(suite, signum):
    try:
        os.killpg(suite.pid, signum)
    except ProcessLookupError:
        pass


def end_suite(suite):
    """Stop the suite, first giving its own cleanup traps five seconds."""
    signal_group(suite, signal.SIGTERM)
    try:
        suite.wait(timeout=5)
    except subprocess.TimeoutExpired:
        pass
    signal_group(suite, signal.SIGKILL)


def main():
    limit = int(sys.argv[1])
    command = sys.argv[2:]

    class Interrupted(Exception):
        pass

    def interrupt(signum, _frame):
        raise Interrupted(signum)

    try:
        suite = subprocess.Popen(command, stdin=subprocess.DEVNULL, start_new_session=True)
    except OSError as exc:
        print(f"FAIL cannot start {command[0]}: {exc.strerror}", file=sys.stderr)
        return 127
    try:
        for signum in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP):
            signal.signal(signum, interrupt)
        status = suite.wait(timeout=limit)
    except subprocess.TimeoutExpired:
        end_suite(suite)
        print(f"FAIL timed out after {limit}s: {' '.join(command)}", file=sys.stderr)
        return 124
    except Interrupted as exc:
        # The suite is outside the terminal's process group, so Ctrl-C reaches
        # only this process. Stop the suite, then die of the same signal so
        # that the runner stops as well.
        signum = exc.args[0]
        end_suite(suite)
        signal.signal(signum, signal.SIG_DFL)
        os.kill(os.getpid(), signum)
        return 128 + signum
    finally:
        # A leftover background process would hold the output pipe open and
        # keep the runner waiting.
        signal_group(suite, signal.SIGKILL)
    return status if status >= 0 else 128 - status


if __name__ == "__main__":
    sys.exit(main())
