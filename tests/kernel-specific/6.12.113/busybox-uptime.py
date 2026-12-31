# Private 6.12.113 test guard; the runner supplies its own target and digest.
import hashlib
import os
import shutil
import stat
import sys


def guarded_uptime(target, digest):
    if os.environ.get("LC_ALL") != "C":
        raise RuntimeError("uptime requires LC_ALL=C")
    entries = os.environ.get("PATH", "").split(":")
    if not entries or any(not item or not os.path.isabs(item) for item in entries):
        raise RuntimeError("invalid attach PATH")
    if not os.path.isabs(target) or os.path.realpath(target) != target:
        raise RuntimeError("invalid runner target")
    if os.execve not in os.supports_fd:
        raise RuntimeError("fd execution unsupported")
    winner = shutil.which("busybox")
    if winner is None or os.path.realpath(winner) != target:
        raise RuntimeError("wrong BusyBox PATH winner")
    fd = os.open(winner, os.O_RDONLY | os.O_CLOEXEC)
    try:
        before = os.fstat(fd)
        expected = os.stat(target)
        if not stat.S_ISREG(before.st_mode) or not os.access(winner, os.X_OK):
            raise RuntimeError("BusyBox is not a regular executable")
        if (before.st_dev, before.st_ino) != (expected.st_dev, expected.st_ino):
            raise RuntimeError("BusyBox open identity differs from target")
        hasher = hashlib.sha256()
        first = True
        while True:
            block = os.read(fd, 65536)
            if not block:
                break
            if first and block[:4] != b"\x7fELF":
                raise RuntimeError("BusyBox is not ELF")
            first = False
            hasher.update(block)
        after = os.fstat(fd)
        identity = lambda st: (st.st_dev, st.st_ino, st.st_size, st.st_mtime_ns, st.st_ctime_ns)
        if first or identity(before) != identity(after) or hasher.hexdigest() != digest:
            raise RuntimeError("BusyBox bytes changed or differ from runner")
        os.execve(fd, ["busybox", "uptime"], os.environ)
        raise RuntimeError("fd exec unexpectedly returned")
    finally:
        os.close(fd)


if __name__ == "__main__":
    if len(sys.argv) != 3:
        raise RuntimeError("expected runner target and SHA256")
    guarded_uptime(sys.argv[1], sys.argv[2])
