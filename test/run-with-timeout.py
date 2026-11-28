#!/usr/bin/env python3
"""Bound an external test command and its child processes."""
import os
import signal
import subprocess
import sys

seconds = int(sys.argv[1])
child = subprocess.Popen(sys.argv[2:], start_new_session=True)
try:
    raise SystemExit(child.wait(timeout=seconds))
except subprocess.TimeoutExpired:
    os.killpg(child.pid, signal.SIGKILL)
    child.wait()
    print('timed out after %s seconds: %s' % (seconds, sys.argv[2]), file=sys.stderr)
    raise SystemExit(124)
