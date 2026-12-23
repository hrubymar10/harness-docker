#!/usr/bin/env python3
"""Run a test command under a PTY with a fixed deadline.

PTY_SEND_NEWLINE=1 sends an empty line immediately; PTY_INPUT sends its UTF-8
text instead.
"""
import errno
import os
import pty
import select
import signal
import subprocess
import sys
import time

master, slave = pty.openpty()
child = subprocess.Popen(sys.argv[1:], stdin=slave, stdout=slave, stderr=slave,
                         start_new_session=True)
os.close(slave)
if 'PTY_INPUT' in os.environ:
    os.write(master, os.environ['PTY_INPUT'].encode())
elif os.environ.get('PTY_SEND_NEWLINE') == '1':
    os.write(master, b'\n')
deadline = time.monotonic() + 30
try:
    while True:
        if time.monotonic() >= deadline:
            raise TimeoutError('PTY command did not finish within 30 seconds')
        ready, _, _ = select.select([master], [], [], 0.1)
        if ready:
            try:
                data = os.read(master, 65536)
            except OSError as exc:
                if exc.errno != errno.EIO:
                    raise
                data = b''
            if data:
                os.write(1, data)
            elif child.poll() is not None:
                break
        elif child.poll() is not None:
            break
    raise SystemExit(child.wait(timeout=1))
except (TimeoutError, subprocess.TimeoutExpired) as exc:
    os.killpg(child.pid, signal.SIGKILL)
    child.wait()
    print(exc, file=sys.stderr)
    raise SystemExit(1)
finally:
    os.close(master)
