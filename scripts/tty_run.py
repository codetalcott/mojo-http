#!/usr/bin/env python3
"""Run a command with a terminal, as a person starting it by hand would.

    python3 scripts/tty_run.py SECONDS LOG -- CMD [ARG...]

CMD runs in a session of its own whose controlling terminal is a
pseudo-terminal, which is also its stdin, stdout and stderr; everything it
writes goes to LOG. Exits with CMD's code (128 + the signal for one a
signal ended), or 124 when CMD is still running after SECONDS, when its
process group is killed and LOG ends with a line saying so.

What it is for: a program that reads from `/dev/tty` fails at once when it
is started with no terminal, which is how CI starts everything, and waits
when a person starts it. OpenSSL's default answer to an encrypted key's
passphrase is such a read, so `smoke-doctor` (SPEC H4) runs the server's
refusal of one through this: without a terminal the hang it guards against
cannot happen, and the row would pass with it.
"""

import os
import pty
import select
import signal
import sys
import time


def _code(status: int) -> int:
    code = os.waitstatus_to_exitcode(status)
    return 128 - code if code < 0 else code


def main(argv: list[str]) -> int:
    if len(argv) < 5 or argv[3] != "--":
        sys.exit("usage: tty_run.py SECONDS LOG -- CMD [ARG...]")
    limit, log, cmd = float(argv[1]), argv[2], argv[4:]
    pid, fd = pty.fork()
    if pid == 0:
        try:
            os.execvp(cmd[0], cmd)
        finally:
            os._exit(127)
    out = bytearray()
    deadline = time.monotonic() + limit
    status = None
    open_ = True
    while time.monotonic() < deadline:
        if open_ and select.select([fd], [], [], 0.1)[0]:
            try:
                chunk = os.read(fd, 4096)
            except OSError:  # EIO on Linux once the terminal's last user is gone
                chunk = b""
            out += chunk
            open_ = bool(chunk)
        elif not open_:
            time.sleep(0.05)
        done, st = os.waitpid(pid, os.WNOHANG)
        if done:
            status = st
            break
    while open_ and select.select([fd], [], [], 0)[0]:
        try:
            chunk = os.read(fd, 4096)
        except OSError:
            break
        out += chunk
        open_ = bool(chunk)
    if status is None:
        os.killpg(pid, signal.SIGKILL)
        _, status = os.waitpid(pid, 0)
        out += f"\ntty_run: still running after {limit:g} s, killed\n".encode()
        code = 124
    else:
        code = _code(status)
    os.close(fd)
    with open(log, "wb") as f:
        f.write(bytes(out))
    return code


if __name__ == "__main__":
    sys.exit(main(sys.argv))
