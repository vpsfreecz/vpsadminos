"""One unlinked POSIX queue round trip, without notification registration."""

import ctypes
import os


CLONE_NEWIPC = 0x08000000
PAYLOAD = b"livepatch-private-posix-message"
PRIORITY = 3


class QueueAttributes(ctypes.Structure):
    _fields_ = [
        ("flags", ctypes.c_long),
        ("max_messages", ctypes.c_long),
        ("message_size", ctypes.c_long),
        ("current_messages", ctypes.c_long),
        ("reserved", ctypes.c_long * 4),
    ]


def require(condition, message):
    if not condition:
        raise RuntimeError(message)


def checked(result, operation):
    if result == -1:
        error = ctypes.get_errno()
        raise OSError(error, operation + ": " + os.strerror(error))
    return result


def main():
    libc = ctypes.CDLL(None, use_errno=True)
    libc.unshare.argtypes = [ctypes.c_int]
    libc.unshare.restype = ctypes.c_int
    libc.mq_open.argtypes = [
        ctypes.c_char_p, ctypes.c_int, ctypes.c_uint, ctypes.POINTER(QueueAttributes)
    ]
    libc.mq_open.restype = ctypes.c_int
    libc.mq_unlink.argtypes = [ctypes.c_char_p]
    libc.mq_unlink.restype = ctypes.c_int
    libc.mq_send.argtypes = [ctypes.c_int, ctypes.c_void_p, ctypes.c_size_t, ctypes.c_uint]
    libc.mq_send.restype = ctypes.c_int
    libc.mq_receive.argtypes = [
        ctypes.c_int, ctypes.c_void_p, ctypes.c_size_t, ctypes.POINTER(ctypes.c_uint)
    ]
    libc.mq_receive.restype = ctypes.c_ssize_t
    libc.mq_close.argtypes = [ctypes.c_int]
    libc.mq_close.restype = ctypes.c_int

    previous = os.stat("/proc/self/ns/ipc")
    checked(libc.unshare(CLONE_NEWIPC), "unshare IPC namespace")
    current = os.stat("/proc/self/ns/ipc")
    require(
        (previous.st_dev, previous.st_ino) != (current.st_dev, current.st_ino),
        "private IPC namespace was not established",
    )
    os.umask(0o077)
    name = ("/livepatch-" + os.urandom(16).hex()).encode("ascii")
    attributes = QueueAttributes(max_messages=1, message_size=64)
    flags = os.O_RDWR | os.O_CREAT | os.O_EXCL | os.O_NONBLOCK | os.O_CLOEXEC
    queue = checked(libc.mq_open(name, flags, 0o600, ctypes.byref(attributes)), "mq_open")
    try:
        # Unlink before any message operation. There is only this one descriptor,
        # no notification owner, and no child or thread retaining the namespace.
        require(checked(libc.mq_unlink(name), "mq_unlink") == 0, "unexpected unlink result")
        require(checked(libc.mq_send(queue, PAYLOAD, len(PAYLOAD), PRIORITY), "mq_send") == 0,
                "unexpected send result")
        received = ctypes.create_string_buffer(64)
        priority = ctypes.c_uint()
        length = checked(libc.mq_receive(queue, received, 64, ctypes.byref(priority)), "mq_receive")
        require(length == len(PAYLOAD), "message length changed")
        require(received.raw[:length] == PAYLOAD, "message bytes changed")
        require(priority.value == PRIORITY, "message priority changed")
    finally:
        # Last close reaches final eviction. Cleanup failures fail the operation;
        # namespace teardown on helper death is containment, not success credit.
        require(checked(libc.mq_close(queue), "mq_close") == 0, "unexpected close result")


if __name__ == "__main__":
    main()
