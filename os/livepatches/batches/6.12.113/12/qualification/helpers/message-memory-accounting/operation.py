"""One ordinary message round trip; the caller enforces the wall deadline."""

import ctypes
import os


IPC_PRIVATE = 0
IPC_CREAT = 0o1000
IPC_EXCL = 0o2000
IPC_NOWAIT = 0o4000
IPC_RMID = 0
CLONE_NEWIPC = 0x08000000
PAYLOAD = b"livepatch-private-sysv-message"
MESSAGE_TYPE = 7


class Message(ctypes.Structure):
    _fields_ = [("message_type", ctypes.c_long), ("payload", ctypes.c_char * 64)]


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
    libc.msgget.argtypes = [ctypes.c_int, ctypes.c_int]
    libc.msgget.restype = ctypes.c_int
    libc.msgsnd.argtypes = [ctypes.c_int, ctypes.c_void_p, ctypes.c_size_t, ctypes.c_int]
    libc.msgsnd.restype = ctypes.c_int
    libc.msgrcv.argtypes = [
        ctypes.c_int, ctypes.c_void_p, ctypes.c_size_t, ctypes.c_long, ctypes.c_int
    ]
    libc.msgrcv.restype = ctypes.c_ssize_t
    libc.msgctl.argtypes = [ctypes.c_int, ctypes.c_int, ctypes.c_void_p]
    libc.msgctl.restype = ctypes.c_int

    previous = os.stat("/proc/self/ns/ipc")
    checked(libc.unshare(CLONE_NEWIPC), "unshare IPC namespace")
    current = os.stat("/proc/self/ns/ipc")
    require(
        (previous.st_dev, previous.st_ino) != (current.st_dev, current.st_ino),
        "private IPC namespace was not established",
    )

    # No children or threads inherit this namespace. Process death also releases
    # the namespace and its objects if the independent deadline kills the helper.
    queue = checked(libc.msgget(IPC_PRIVATE, IPC_CREAT | IPC_EXCL | 0o600), "msgget")
    try:
        sent = Message()
        sent.message_type = MESSAGE_TYPE
        sent.payload = PAYLOAD
        require(
            checked(libc.msgsnd(queue, ctypes.byref(sent), len(PAYLOAD), IPC_NOWAIT), "msgsnd") == 0,
            "unexpected send result",
        )
        received = Message()
        length = checked(
            libc.msgrcv(queue, ctypes.byref(received), 64, MESSAGE_TYPE, IPC_NOWAIT),
            "msgrcv",
        )
        require(length == len(PAYLOAD), "message length changed")
        require(received.message_type == MESSAGE_TYPE, "message type changed")
        data = ctypes.string_at(ctypes.addressof(received) + Message.payload.offset, length)
        require(data == PAYLOAD, "message bytes changed")
    finally:
        require(checked(libc.msgctl(queue, IPC_RMID, None), "IPC_RMID") == 0,
                "unexpected queue removal result")


if __name__ == "__main__":
    main()
