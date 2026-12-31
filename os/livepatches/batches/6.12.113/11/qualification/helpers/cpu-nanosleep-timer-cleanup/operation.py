"""Ordinary process-CPU-clock sleep; no signal, restart or target-exit race."""

import ctypes
import threading
import time

DURATION_NS = 20_000_000
CLOCK_PROCESS_CPUTIME_ID = 2


class Timespec(ctypes.Structure):
    _fields_ = [("tv_sec", ctypes.c_long), ("tv_nsec", ctypes.c_long)]


def require(condition, message):
    if not condition:
        raise RuntimeError(message)


def main():
    require(ctypes.sizeof(ctypes.c_long) == 8, "requires x86_64 timespec ABI")
    libc = ctypes.CDLL(None, use_errno=True)
    nanosleep = libc.clock_nanosleep
    nanosleep.argtypes = [
        ctypes.c_int, ctypes.c_int, ctypes.POINTER(Timespec),
        ctypes.POINTER(Timespec),
    ]
    nanosleep.restype = ctypes.c_int
    stop = threading.Event()
    ready = threading.Event()
    work = [0]
    errors = []

    def burn():
        try:
            while not stop.is_set():
                for _ in range(1000):
                    work[0] += 1
                ready.set()
        except BaseException as error:
            errors.append(error)
            ready.set()

    # A failed join is a failure, never a successful orphaned helper. The outer
    # independent wall deadline also bounds a stuck sleep or cleanup process.
    helper = threading.Thread(target=burn, daemon=True)
    helper.start()
    try:
        require(ready.wait(1), "CPU helper did not start")
        require(helper.is_alive() and not errors, "CPU helper failed before sleep")
        before_work = work[0]
        before_cpu = time.clock_gettime_ns(CLOCK_PROCESS_CPUTIME_ID)
        duration = Timespec(0, DURATION_NS)
        # CDLL releases the GIL, so the helper can advance the process clock.
        result = nanosleep(CLOCK_PROCESS_CPUTIME_ID, 0, ctypes.byref(duration), None)
        after_cpu = time.clock_gettime_ns(CLOCK_PROCESS_CPUTIME_ID)
        require(result == 0, "CPU-time sleep failed or was interrupted")
        require(after_cpu - before_cpu >= DURATION_NS, "CPU-time sleep ended early")
        require(helper.is_alive() and not errors, "CPU helper exited during sleep")
        require(work[0] > before_work, "CPU helper made no sleep-time progress")
    finally:
        stop.set()
        helper.join(1)
        require(not helper.is_alive(), "CPU helper did not stop")
        require(not errors, "CPU helper failed")


if __name__ == "__main__":
    main()
