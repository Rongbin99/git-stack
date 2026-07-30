#!/usr/bin/env python3
"""Run a command attached to a real pty, so `[[ -t 0 ]]` is true.

git-stack's interactive paths (fzf, the numbered picker, git's editor) are gated
on stdin being a terminal, and a headless test shell cannot satisfy that. This
allocates a pty, optionally types into it, and reports the child's output and
exit status so the harness can assert on the human-facing behaviour too.

Usage: pty_run.py <cwd> <cmd> [args...]
       GT_PTY_INPUT  text to type into the pty (optional)
       GT_PTY_TIMEOUT  seconds before giving up (default 20)
"""
import os
import pty
import select
import subprocess
import sys
import time

TIMEOUT_EXIT = 124


def main() -> int:
    if len(sys.argv) < 3:
        sys.stderr.write("usage: pty_run.py <cwd> <cmd> [args...]\n")
        return 2
    cwd, cmd = sys.argv[1], sys.argv[2:]
    typed = os.environ.get("GT_PTY_INPUT", "")
    timeout = float(os.environ.get("GT_PTY_TIMEOUT", "20"))

    master, slave = pty.openpty()
    proc = subprocess.Popen(
        cmd, cwd=cwd, stdin=slave, stdout=slave, stderr=slave, close_fds=True
    )
    os.close(slave)
    if typed:
        os.write(master, typed.encode())

    chunks = []
    deadline = time.monotonic() + timeout
    timed_out = False
    while True:
        if time.monotonic() > deadline:
            timed_out = True
            proc.kill()
            break
        try:
            readable, _, _ = select.select([master], [], [], 0.1)
        except OSError:
            break
        if readable:
            try:
                data = os.read(master, 4096)
            except OSError:  # slave side closed
                break
            if not data:
                break
            chunks.append(data)
        elif proc.poll() is not None:
            break

    rc = proc.wait()
    os.close(master)
    text = b"".join(chunks).decode("utf-8", "replace").replace("\r\n", "\n")
    sys.stdout.write(text)
    if timed_out:
        sys.stdout.write("\n[pty_run: timed out after %gs]\n" % timeout)
        return TIMEOUT_EXIT
    # Negative rc means the child died on a signal.
    return rc if rc >= 0 else 128 - rc


if __name__ == "__main__":
    sys.exit(main())
