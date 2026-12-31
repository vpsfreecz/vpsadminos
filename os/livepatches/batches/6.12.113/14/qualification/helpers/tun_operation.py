"""Ordinary idle TAP teardown, not a race or corruption reproduction.

One fresh unnamed netns and one nonpersistent link per invocation. Delete and
verify absence while the sole idle NAPI queue is still open, then close it.
The caller supplies an independent wall deadline. Unsupported guards fail.
"""

import ctypes
import fcntl
import json
import os
import signal
import stat
import struct
import subprocess
import time


LINK = "lp14tap"
TUNSETIFF = 0x400454CA
TUNGETFEATURES = 0x800454CF
TUNGETIFF = 0x800454D2
IFF_TAP = 0x0002
IFF_NAPI = 0x0010
IFF_NAPI_FRAGS = 0x0020
IFF_MULTI_QUEUE = 0x0100
IFF_DETACH_QUEUE = 0x0400
IFF_PERSIST = 0x0800
IFF_NO_PI = 0x1000
FLAGS = IFF_TAP | IFF_NAPI | IFF_NAPI_FRAGS | IFF_NO_PI
LIBC = ctypes.CDLL(None, use_errno=True)
LIBC.prctl.argtypes = [ctypes.c_int] + [ctypes.c_ulong] * 4
LIBC.prctl.restype = ctypes.c_int


def require(condition, message):
    if not condition:
        raise RuntimeError(message)


def namespace_id(fd):
    st = os.fstat(fd)
    return st.st_dev, st.st_ino


class Deadline:
    def __init__(self, seconds):
        self.end = time.monotonic() + seconds

    def remaining(self):
        value = self.end - time.monotonic()
        require(value > 0, "operation deadline expired")
        return min(value, 2.0)


class PrivateTap:
    def __init__(self):
        self.original = None
        self.private = None
        self.queue = None
        self.link_may_exist = False
        self.deadline = Deadline(12)

    def __enter__(self):
        self.original = os.open("/proc/self/ns/net", os.O_RDONLY | os.O_CLOEXEC)
        return self

    def guard(self):
        require(self.private is not None, "private namespace unavailable")
        require(
            namespace_id(self.private) != namespace_id(self.original),
            "host namespace operation refused",
        )
        current = os.stat("/proc/self/ns/net")
        require(
            (current.st_dev, current.st_ino) == namespace_id(self.private),
            "private namespace entry mismatch",
        )

    def create_namespace(self):
        os.unshare(os.CLONE_NEWNET)
        self.private = os.open("/proc/self/ns/net", os.O_RDONLY | os.O_CLOEXEC)
        # No device, ioctl or link command is permitted before this guard.
        self.guard()

    def run(self, *argv, deadline=None):
        self.guard()
        parent = os.getpid()

        def contain_child():
            # This single-threaded helper waits/reaps every command. Kill the
            # command too if the independent outer deadline kills this parent.
            if LIBC.prctl(1, signal.SIGKILL, 0, 0, 0) != 0 or os.getppid() != parent:
                os._exit(1)

        result = subprocess.run(
            argv,
            check=True,
            capture_output=True,
            text=True,
            timeout=(deadline or self.deadline).remaining(),
            env=dict(os.environ, LC_ALL="C"),
            preexec_fn=contain_child,
        )
        return result.stdout

    def links(self, deadline=None):
        rows = json.loads(self.run("ip", "-j", "-d", "link", "show", deadline=deadline))
        require(isinstance(rows, list), "invalid link inventory")
        names = [row["ifname"] for row in rows]
        require(len(names) == len(set(names)), "duplicate link inventory")
        return {row["ifname"]: row for row in rows}

    def ioctl(self, command, argument):
        self.guard()
        self.deadline.remaining()
        return fcntl.ioctl(self.queue, command, argument)

    def attach(self):
        require(LINK not in self.links(), "private TAP name already exists")
        self.guard()
        self.queue = os.open(
            "/dev/net/tun", os.O_RDWR | os.O_CLOEXEC | os.O_NONBLOCK | os.O_NOFOLLOW
        )
        node = os.fstat(self.queue)
        require(
            stat.S_ISCHR(node.st_mode) and node.st_rdev == os.makedev(10, 200),
            "unexpected TUN device node",
        )
        features = struct.unpack("=I", self.ioctl(TUNGETFEATURES, bytes(4)))[0]
        require(features & FLAGS == FLAGS, "required TAP/NAPI features unavailable")
        request = struct.pack("=16sH22x", LINK.encode(), FLAGS)
        self.link_may_exist = True  # Also inspect cleanup after an ioctl failure.
        result = self.ioctl(TUNSETIFF, request)
        require(result[:16].split(b"\0", 1)[0] == LINK.encode(), "TAP name mismatch")
        result = self.ioctl(TUNGETIFF, bytes(40))
        name, flags = struct.unpack_from("=16sH", result)
        require(name.split(b"\0", 1)[0] == LINK.encode(), "attached queue name mismatch")
        require(flags & FLAGS == FLAGS, "attached TAP/NAPI flags mismatch")
        require(
            not flags & (IFF_MULTI_QUEUE | IFF_DETACH_QUEUE | IFF_PERSIST),
            "queue must be single, attached and nonpersistent",
        )
        row = self.links().get(LINK)
        require(
            row is not None
            and row["ifindex"] > 0
            and row.get("linkinfo", {}).get("info_kind") == "tun",
            "private TUN link identity mismatch",
        )

    def delete_attached(self):
        require(self.queue is not None, "attached queue unavailable")
        os.fstat(self.queue)
        self.run("ip", "link", "delete", "dev", LINK)
        require(LINK not in self.links(), "TAP remains after synchronous deletion")
        self.link_may_exist = False
        # Closing earlier can bypass tun_detach_all's queue-deletion loops.
        os.close(self.queue)
        self.queue = None

    def __exit__(self, *_):
        errors = []
        cleanup = Deadline(4)
        try:
            if self.link_may_exist:
                if LINK in self.links(cleanup):
                    self.run("ip", "link", "delete", "dev", LINK, deadline=cleanup)
                require(LINK not in self.links(cleanup), "private TAP cleanup incomplete")
                self.link_may_exist = False
        except Exception as error:
            errors.append(error)
        finally:
            # Always close owned descriptors, including after failed deletion.
            # Process exit also releases the unnamed namespace on a hard timeout.
            for fd in [self.queue]:
                if fd is not None:
                    try:
                        os.close(fd)
                    except Exception as error:
                        errors.append(error)
            self.queue = None
            try:
                os.setns(self.original, os.CLONE_NEWNET)
                current = os.stat("/proc/self/ns/net")
                require(
                    (current.st_dev, current.st_ino) == namespace_id(self.original),
                    "original namespace restoration failed",
                )
            except Exception as error:
                errors.append(error)
            for fd in [self.private, self.original]:
                if fd is not None:
                    try:
                        os.close(fd)
                    except Exception as error:
                        errors.append(error)
        if errors:
            raise ExceptionGroup("private TAP cleanup failed", errors)


def main():
    with PrivateTap() as tap:
        tap.create_namespace()
        tap.attach()
        tap.delete_attached()


if __name__ == "__main__":
    main()
