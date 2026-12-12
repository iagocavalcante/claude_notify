"""Tie a preview process group to the lifetime of its Erlang port."""
import os
import select
import signal
import subprocess
import sys
import time


def main():
    child = subprocess.Popen(sys.argv[1:], stdin=subprocess.DEVNULL, start_new_session=True)
    try:
        while child.poll() is None:
            readable, _, _ = select.select([sys.stdin], [], [], 0.25)
            if readable and not os.read(0, 1):
                break
    finally:
        # A dev server may ignore stdin or leave its own worker children behind.
        try:
            os.killpg(child.pid, signal.SIGTERM)
            deadline = time.monotonic() + 2
            while time.monotonic() < deadline:
                child.poll()
                os.killpg(child.pid, 0)
                time.sleep(0.05)
            os.killpg(child.pid, signal.SIGKILL)
        except ProcessLookupError:
            pass
        child.wait()
    return child.returncode


if __name__ == "__main__":
    sys.exit(main())
