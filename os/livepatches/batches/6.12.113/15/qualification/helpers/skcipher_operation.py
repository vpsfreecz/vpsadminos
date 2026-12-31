"""Ordinary synchronous socket I/O, not a defect or security test.

Use RFC 3602's single-block fixture, also present in Linux crypto/testmgr.h's
first aes_cbc_tv_template entry. No partial blocks, MSG_MORE or races. Each
call is bounded; the caller also supplies an independent wall deadline.
Unsupported providers or permissions fail. Close operation before parent.
"""

from contextlib import ExitStack
import socket
import time


KEY = bytes.fromhex("06a9214036b8a15b512e03d534120006")
IV = bytes.fromhex("3dafba429d9eb430b422da802c9fac41")
INPUT = b"Single block msg"
EXPECTED = bytes.fromhex("e353779c1079aeb82708942dbe77181a")


def require(condition, message):
    if not condition:
        raise RuntimeError(message)


def guard():
    require(
        all(
            hasattr(socket, name)
            for name in (
                "AF_ALG",
                "SOL_ALG",
                "ALG_SET_KEY",
                "ALG_OP_ENCRYPT",
                "SOCK_SEQPACKET",
                "SOCK_CLOEXEC",
            )
        )
        and hasattr(socket.socket, "sendmsg_afalg")
        and hasattr(socket.socket, "recvmsg"),
        "required AF_ALG synchronous socket interface unavailable",
    )
    require(
        len(KEY) == len(IV) == len(INPUT) == len(EXPECTED) == 16,
        "invalid single-block public fixture",
    )


class Deadline:
    def __init__(self, seconds):
        self.end = time.monotonic() + seconds

    def remaining(self):
        value = self.end - time.monotonic()
        require(value > 0, "socket operation deadline expired")
        return min(value, 2.0)


def main():
    guard()  # No socket or provider operation before the interface guard.
    deadline = Deadline(10)
    with ExitStack() as stack:
        parent = stack.enter_context(
            socket.socket(socket.AF_ALG, socket.SOCK_SEQPACKET | socket.SOCK_CLOEXEC, 0)
        )
        parent.settimeout(deadline.remaining())
        # bind/setsockopt errors, including denied or missing providers, fail.
        parent.bind(("skcipher", "cbc(aes)"))
        parent.setsockopt(socket.SOL_ALG, socket.ALG_SET_KEY, KEY)
        parent.settimeout(deadline.remaining())
        operation, _ = parent.accept()
        operation = stack.enter_context(operation)
        operation.settimeout(deadline.remaining())
        # Python defaults sendmsg_afalg to MSG_MORE; explicitly complete the
        # single aligned request. Never retry a short send as a second request.
        count = operation.sendmsg_afalg(
            [INPUT], op=socket.ALG_OP_ENCRYPT, iv=IV, flags=0
        )
        require(count == len(INPUT), "short synchronous socket send")
        operation.settimeout(deadline.remaining())
        data, ancillary, flags, _ = operation.recvmsg(len(EXPECTED), 0)
        require(len(data) == len(EXPECTED), "short synchronous socket receive")
        require(not ancillary and flags == 0, "unexpected socket receive metadata")
        require(data == EXPECTED, "ordinary socket output mismatch")
        # ExitStack closes operation first and parent even if an earlier close
        # fails. Cleanup exceptions fail; only a normal exit counts progress.


if __name__ == "__main__":
    main()
