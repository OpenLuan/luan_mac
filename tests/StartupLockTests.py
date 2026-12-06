#!/usr/bin/env python3
"""Exercise the real kernel lock, including automatic SIGKILL release."""
import fcntl
import os
from pathlib import Path
import subprocess
import sys
import time

if sys.argv[1] == "--hold":
    with open(sys.argv[2], "a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        print("locked", flush=True)
        time.sleep(30)
    sys.exit(0)

script, root, runtime, binary = sys.argv[1:]
root = Path(root)
root.mkdir()
(root / "runtime").symlink_to(root / "stale-runtime")
holder = subprocess.Popen([sys.executable, __file__, "--hold", str(root / ".cli-start.flock")], stdout=subprocess.PIPE, text=True)
env = dict(os.environ, DOCROOT=str(root), RUNTIME_DIR=runtime, LUAN_BIN=binary, MOCK_CURL_RESULT="1")
try:
    assert holder.stdout.readline().strip() == "locked"
    result = subprocess.run(["/bin/bash", script, "--port", "19874"], env=env, capture_output=True, text=True, timeout=10)
    assert result.returncode != 0 and "another CLI startup" in result.stderr, result
    assert os.readlink(root / "runtime") == str(root / "stale-runtime")
    holder.kill()
    holder.wait(timeout=5)
    # A legacy directory and the persistent unlocked flock file must not block.
    (root / ".cli-start.lock").mkdir()
    result = subprocess.run(["/bin/bash", script, "--port", "19874"], env=env, capture_output=True, text=True, timeout=10)
    assert result.returncode == 0, result
    assert os.readlink(root / "runtime") == runtime
    # Legacy lock directories and persistent unlocked files are harmless.
    assert (root / ".cli-start.lock").is_dir()
    with open(root / ".cli-start.flock", "a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
finally:
    if holder.poll() is None:
        holder.kill()
        holder.wait(timeout=5)
