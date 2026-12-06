#!/usr/bin/env python3
"""Hold a kernel startup lock while re-executing the foreground launcher."""
import fcntl
import os
import sys

root, script, *args = sys.argv[1:]
fd = os.open(os.path.join(root, ".cli-start.flock"), os.O_RDWR | os.O_CREAT, 0o600)
try:
    fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
except BlockingIOError:
    print("error: another CLI startup is preparing this document root; refusing to start", file=sys.stderr)
    sys.exit(1)
if fd != 9:
    os.dup2(fd, 9)
    os.close(fd)
os.set_inheritable(9, True)
os.environ["LUAN_START_LOCK_HELD"] = "1"
os.execv("/bin/bash", ["/bin/bash", script, *args])
