"""Release-local ordinary operations, not defect or transition reproductions.

Every invocation owns fresh unnamed network namespaces. No named namespace,
background receiver, host link, firewall rule or persistent socket is used.
The caller supplies an independent wall deadline; failures never count progress.
"""

import contextlib
import ctypes
import json
import os
import signal
import socket
import struct
import subprocess
import sys
import time


PAYLOAD = bytes(range(256)) * 16  # Immutable until this process exits.
TX = "lp13tx"
RX = "lp13rx"
SO_ZEROCOPY = 60
MSG_ZEROCOPY = 0x4000000
IP_RECVERR = 11
IPV6_MTU_DISCOVER = 23
IPV6_PMTUDISC_DONT = 0
IPV6_DONTFRAG = 62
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


class PrivateNetwork:
    def __init__(self):
        self.original = None
        self.namespaces = {}
        self.pair_may_exist = False
        self.deadline = Deadline(12)

    def create(self, name):
        os.unshare(os.CLONE_NEWNET)
        fd = os.open("/proc/self/ns/net", os.O_RDONLY | os.O_CLOEXEC)
        self.namespaces[name] = fd
        known = [namespace_id(self.original)] + [
            namespace_id(other)
            for key, other in self.namespaces.items()
            if key != name
        ]
        require(namespace_id(fd) not in known, "network namespace was not isolated")
        # No socket, device or command is permitted before this check.
        self.enter(name)

    def enter(self, name):
        fd = self.namespaces[name]
        os.setns(fd, os.CLONE_NEWNET)
        require(
            (os.stat("/proc/self/ns/net").st_dev, os.stat("/proc/self/ns/net").st_ino)
            == namespace_id(fd),
            "network namespace entry mismatch",
        )

    def run(self, namespace, *argv, deadline=None):
        fd = self.namespaces[namespace]
        require(
            namespace_id(fd) != namespace_id(self.original),
            "host namespace command refused",
        )
        parent = os.getpid()

        def enter_child():
            # This single-threaded helper waits/reaps every command. Also kill a
            # command if the independent outer deadline kills its parent first.
            if LIBC.prctl(1, signal.SIGKILL, 0, 0, 0) != 0 or os.getppid() != parent:
                os._exit(1)
            os.setns(fd, os.CLONE_NEWNET)

        result = subprocess.run(
            argv,
            check=True,
            capture_output=True,
            text=True,
            timeout=(deadline or self.deadline).remaining(),
            env=dict(os.environ, LC_ALL="C"),
            pass_fds=(fd,),
            preexec_fn=enter_child,
        )
        return result.stdout

    def links(self, namespace, deadline):
        rows = json.loads(self.run(namespace, "ip", "-j", "link", "show", deadline=deadline))
        require(isinstance(rows, list), "invalid link inventory")
        return {row["ifname"] for row in rows}

    def veth(self, mtu):
        self.create("tx")
        self.pair_may_exist = True  # A command timeout must still inspect cleanup.
        self.run("tx", "ip", "link", "add", TX, "type", "veth", "peer", "name", RX)
        self.create("rx")
        # The checked child enters tx; this live parent remains in rx. No named
        # namespace or keeper process can accidentally retain either namespace.
        self.run("tx", "ip", "link", "set", RX, "netns", str(os.getpid()))
        for name, link in (("tx", TX), ("rx", RX)):
            self.run(name, "ip", "link", "set", "lo", "up")
            self.run(name, "ip", "link", "set", link, "mtu", str(mtu), "up")
            row = json.loads(self.run(name, "ip", "-j", "link", "show", "dev", link))
            require(
                len(row) == 1 and row[0]["mtu"] == mtu and "UP" in row[0]["flags"],
                "veth MTU/up guard failed",
            )

    def __enter__(self):
        self.original = os.open("/proc/self/ns/net", os.O_RDONLY | os.O_CLOEXEC)
        return self

    def __exit__(self, *_):
        errors = []
        cleanup = Deadline(4)
        try:
            if self.pair_may_exist:
                for name in self.namespaces:
                    links = self.links(name, cleanup)
                    for link in (TX, RX):
                        if link in links:
                            self.run(name, "ip", "link", "delete", "dev", link, deadline=cleanup)
                            break  # Deleting either end deletes the pair.
                for name in self.namespaces:
                    require(not ({TX, RX} & self.links(name, cleanup)), "veth cleanup incomplete")
        except Exception as error:
            errors.append(error)
        finally:
            try:
                os.setns(self.original, os.CLONE_NEWNET)
                current = os.stat("/proc/self/ns/net")
                require(
                    (current.st_dev, current.st_ino) == namespace_id(self.original),
                    "original namespace restoration failed",
                )
            except Exception as error:
                errors.append(error)
            for fd in [*self.namespaces.values(), self.original]:
                try:
                    os.close(fd)
                except Exception as error:
                    errors.append(error)
        if errors:
            raise ExceptionGroup("private network cleanup failed", errors)


def features(network, namespace, interface):
    text = network.run(namespace, "ethtool", "-k", interface)
    result = {}
    for line in text.splitlines():
        if ":" not in line:
            continue
        key, value = line.strip().split(":", 1)
        values = value.split()
        if values and values[0] in ("on", "off"):
            require(key not in result, "duplicate offload feature")
            result[key] = values[0]
    require(result, "offload features unavailable")
    return result


def require_tso_off(values):
    require(values.get("tcp-segmentation-offload") == "off", "sender TSO is not off")
    require(values.get("generic-segmentation-offload") == "off", "sender GSO is not off")
    children = {
        key: value for key, value in values.items()
        if key.startswith("tx-tcp") and key.endswith("segmentation")
    }
    require(
        "tx-tcp-segmentation" in children and "tx-tcp6-segmentation" in children,
        "sender TCP segmentation guards unavailable",
    )
    require(all(value == "off" for value in children.values()), "sender TCP segmentation feature remains on")


def reassembly_counters():
    with open("/proc/net/snmp6", encoding="ascii") as stream:
        values = dict(line.split() for line in stream if line.strip())
    return {key: int(values[key]) for key in ("Ip6ReasmReqds", "Ip6ReasmOKs", "Ip6ReasmFails")}


def require_reassembly(before, after):
    require(after["Ip6ReasmReqds"] - before["Ip6ReasmReqds"] >= 2, "native IPv6 fragments were not observed")
    require(after["Ip6ReasmOKs"] - before["Ip6ReasmOKs"] == 1, "native IPv6 reassembly did not complete once")
    require(after["Ip6ReasmFails"] == before["Ip6ReasmFails"], "native IPv6 reassembly failure")


def fragment_operation():
    with PrivateNetwork() as network, contextlib.ExitStack() as stack:
        network.veth(1280)
        for name, link, address in (("tx", TX, "fd42:13::1/64"), ("rx", RX, "fd42:13::2/64")):
            network.run(name, "ip", "-6", "addr", "add", address, "dev", link, "nodad")
        network.enter("rx")
        receiver = stack.enter_context(socket.socket(socket.AF_INET6, socket.SOCK_DGRAM))
        receiver.bind(("fd42:13::2", 0))
        destination = receiver.getsockname()
        before = reassembly_counters()
        network.enter("tx")
        sender = stack.enter_context(socket.socket(socket.AF_INET6, socket.SOCK_DGRAM))
        sender.bind(("fd42:13::1", 0))
        sender.settimeout(network.deadline.remaining())
        sender.setsockopt(socket.IPPROTO_IPV6, IPV6_MTU_DISCOVER, IPV6_PMTUDISC_DONT)
        sender.setsockopt(socket.IPPROTO_IPV6, IPV6_DONTFRAG, 0)
        require(
            sender.getsockopt(socket.IPPROTO_IPV6, IPV6_MTU_DISCOVER) == IPV6_PMTUDISC_DONT
            and sender.getsockopt(socket.IPPROTO_IPV6, IPV6_DONTFRAG) == 0,
            "IPv6 fragmentation socket guard failed",
        )
        require(sender.sendto(PAYLOAD, destination) == len(PAYLOAD), "short UDP6 send")
        receiver.settimeout(network.deadline.remaining())
        data, control, flags, peer = receiver.recvmsg(len(PAYLOAD) + 1, 0)
        require(data == PAYLOAD and not control and flags == 0, "UDP6 payload or truncation mismatch")
        require(peer == sender.getsockname(), "UDP6 peer mismatch")
        network.enter("rx")
        require_reassembly(before, reassembly_counters())


def tcp_pair(network, stack, loopback=False):
    network.enter("rx")
    listener = stack.enter_context(socket.socket(socket.AF_INET, socket.SOCK_STREAM))
    listener.settimeout(network.deadline.remaining())
    listener.bind(("127.0.0.1" if loopback else "192.0.2.2", 0))
    listener.listen(1)
    network.enter("rx" if loopback else "tx")
    sender = stack.enter_context(socket.socket(socket.AF_INET, socket.SOCK_STREAM))
    sender.settimeout(network.deadline.remaining())
    sender.bind(("127.0.0.1" if loopback else "192.0.2.1", 0))
    sender.connect(listener.getsockname())
    receiver, peer = listener.accept()
    stack.enter_context(receiver)
    require(
        peer == sender.getsockname() and sender.getpeername() == receiver.getsockname(),
        "TCP peer mismatch",
    )
    return sender, receiver


def receive_exact(network, receiver, expected):
    data = bytearray()
    while True:
        receiver.settimeout(network.deadline.remaining())
        chunk = receiver.recv(len(expected) + 1 - len(data))
        if not chunk:
            break
        data.extend(chunk)
        require(len(data) <= len(expected), "excess TCP data")
    require(data == expected, "TCP payload mismatch")


def gro_operation():
    with PrivateNetwork() as network:
        network.veth(1500)
        for name, link, address in (("tx", TX, "192.0.2.1/30"), ("rx", RX, "192.0.2.2/30")):
            network.run(name, "ip", "addr", "add", address, "dev", link)
        network.run("tx", "ethtool", "-K", TX, "tso", "off", "gso", "off")
        require_tso_off(features(network, "tx", TX))
        for gro in ("on", "off"):
            network.run("rx", "ethtool", "-K", RX, "gro", gro)
            require(features(network, "rx", RX).get("generic-receive-offload") == gro, "receiver GRO guard failed")
            with contextlib.ExitStack() as stack:
                sender, receiver = tcp_pair(network, stack)
                payload = PAYLOAD * 4
                mss = sender.getsockopt(socket.IPPROTO_TCP, socket.TCP_MAXSEG)
                require(256 <= mss < len(payload), "TCP transfer is not multi-segment")
                sender.sendall(payload)
                sender.shutdown(socket.SHUT_WR)
                receive_exact(network, receiver, payload)
            require_tso_off(features(network, "tx", TX))
            require(features(network, "rx", RX).get("generic-receive-offload") == gro, "receiver GRO changed during transfer")


def require_completion(data, ancillary, flags):
    require(not data and flags == socket.MSG_ERRQUEUE, "zerocopy error-queue data or truncation mismatch")
    require(len(ancillary) == 1, "unexpected zerocopy ancillary count")
    level, kind, value = ancillary[0]
    require(
        level == socket.SOL_IP and kind == IP_RECVERR and len(value) >= 16,
        "unexpected zerocopy ancillary type",
    )
    error, origin, event_type, code, pad, first, last = struct.unpack("=IBBBBII", value[:16])
    require(
        error == 0 and origin == 5 and event_type == 0 and code in (0, 1)
        and pad == 0 and first == 0 and last == 0,
        "invalid zerocopy completion or send ID",
    )


def drain_completion(network, sender):
    # MSG_DONTWAIT alone does not disable Python's socket-timeout polling.
    # Make the queue read nonblocking and keep the independent deadline in charge.
    sender.setblocking(False)
    while True:
        network.deadline.remaining()
        try:
            result = sender.recvmsg(1, 256, socket.MSG_ERRQUEUE | socket.MSG_DONTWAIT)
        except BlockingIOError:
            time.sleep(0.005)
            continue
        require_completion(*result[:3])
        break
    try:
        sender.recvmsg(1, 256, socket.MSG_ERRQUEUE | socket.MSG_DONTWAIT)
    except BlockingIOError:
        return
    raise RuntimeError("unexpected extra zerocopy completion")


def zerocopy_operation():
    with PrivateNetwork() as network, contextlib.ExitStack() as stack:
        network.create("rx")
        network.run("rx", "ip", "link", "set", "lo", "up")
        values = features(network, "rx", "lo")
        require(
            values.get("scatter-gather") == "on" and values.get("tx-scatter-gather") == "on",
            "loopback scatter/gather unavailable",
        )
        sender, receiver = tcp_pair(network, stack, loopback=True)
        sender.setsockopt(socket.SOL_SOCKET, SO_ZEROCOPY, 1)
        require(sender.getsockopt(socket.SOL_SOCKET, SO_ZEROCOPY) == 1, "SO_ZEROCOPY unavailable")
        count = sender.send(PAYLOAD, MSG_ZEROCOPY)
        require(0 < count <= len(PAYLOAD), "zerocopy send made no progress")
        # Even a partial send owns ID0: drain it before reporting failure. The
        # immutable global buffer is never reused, including on timeout/error.
        try:
            sender.shutdown(socket.SHUT_WR)
            receive_exact(network, receiver, PAYLOAD[:count])
        finally:
            drain_completion(network, sender)
        require(count == len(PAYLOAD), "partial zerocopy send")


if __name__ == "__main__":
    require(len(sys.argv) == 2, "one operation mode is required")
    operations = {
        "fragment": fragment_operation,
        "gro": gro_operation,
        "zerocopy": zerocopy_operation,
    }
    operations[sys.argv[1]]()
