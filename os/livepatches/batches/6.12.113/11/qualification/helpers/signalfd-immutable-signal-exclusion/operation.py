"""Self-only blocked ordinary signals; never generate fatal or forced signals."""

import ctypes
import errno
import os
import select
import signal
import struct

SIGNALS = {signal.SIGUSR1, signal.SIGUSR2}
# The configured target is x86_64 Linux; the syscall takes an 8-byte kernel set.
SYS_SIGNALFD4 = 289


def require(condition, message):
    if not condition:
        raise RuntimeError(message)


def set_mask(libc, fd, signum):
    mask = ctypes.c_uint64(1 << (signum - 1))
    result = libc.syscall(
        ctypes.c_long(SYS_SIGNALFD4), ctypes.c_int(fd), ctypes.byref(mask),
        ctypes.c_size_t(ctypes.sizeof(mask)),
        ctypes.c_int(os.O_CLOEXEC | os.O_NONBLOCK),
    )
    if result == -1:
        error = ctypes.get_errno()
        raise OSError(error, os.strerror(error))
    require(result >= 0 and (fd == -1 or result == fd), "signalfd update changed fd")
    return result


def empty(fd, poller):
    require(poller.poll(0) == [], "unexpected signalfd readiness")
    try:
        os.read(fd, 128)
    except BlockingIOError as error:
        require(error.errno == errno.EAGAIN, "unexpected empty-read error")
    else:
        raise RuntimeError("extra signalfd record")


def roundtrip(libc, fd, signum):
    require(set_mask(libc, fd, signum) == fd, "mask update failed")
    poller = select.poll()
    poller.register(fd, select.POLLIN)
    empty(fd, poller)
    os.kill(os.getpid(), signum)
    require(poller.poll(1000) == [(fd, select.POLLIN)], "signal poll did not complete")
    record = os.read(fd, 128)
    require(len(record) == 128, "short signal record")
    signo, error, code, pid, uid = struct.unpack_from("<IiiII", record)
    require((signo, error, code, pid, uid) ==
            (signum, 0, 0, os.getpid(), os.getuid()), "signal record mismatch")
    empty(fd, poller)
    require(not (signal.sigpending() & SIGNALS), "signal remained pending")


def drain():
    # Failure cleanup consumes only our blocked benign signals. Never unblock
    # pending signals, and never turn a failed operation into a successful one.
    for _ in range(4):
        if signal.sigtimedwait(SIGNALS, 0) is None:
            break
    require(not (signal.sigpending() & SIGNALS), "cannot safely restore signal mask")


def main():
    require(ctypes.sizeof(ctypes.c_long) == 8, "requires x86_64 syscall ABI")
    libc = ctypes.CDLL(None, use_errno=True)
    libc.syscall.restype = ctypes.c_long
    original = signal.pthread_sigmask(signal.SIG_BLOCK, SIGNALS)
    fd = -1
    try:
        require(not (signal.sigpending() & SIGNALS), "unexpected initial pending signal")
        fd = set_mask(libc, -1, signal.SIGUSR1)
        roundtrip(libc, fd, signal.SIGUSR1)
        roundtrip(libc, fd, signal.SIGUSR2)
    finally:
        try:
            if fd >= 0:
                os.close(fd)
        finally:
            drain()
            signal.pthread_sigmask(signal.SIG_SETMASK, original)


if __name__ == "__main__":
    main()
