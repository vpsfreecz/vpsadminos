"""Ordinary valid capability metadata only; never execute the fixture files."""

import errno
import json
import os
import pathlib
import stat
import struct
import sys

ATTRIBUTE = "security.capability"
CONTENT = b"livepatch capability metadata continuity\n"
# Revision 2, no effective flag, valid permitted masks, no inheritable bits.
CAP_A = struct.pack("<5I", 0x02000000, 1 << 10, 0, 0, 0)
CAP_B = struct.pack("<5I", 0x02000000, 1 << 0, 0, 0, 0)


def require(condition, message):
    if not condition:
        raise RuntimeError(message)


def absent(path):
    try:
        os.getxattr(path, ATTRIBUTE)
    except OSError as error:
        require(error.errno == errno.ENODATA, "unexpected xattr absence error")
    else:
        raise RuntimeError("capability metadata remained after removal")


def identity(path):
    info = os.stat(path, follow_symlinks=False)
    require(stat.S_ISREG(info.st_mode), "fixture is not a regular file")
    require(stat.S_IMODE(info.st_mode) == 0o600, "fixture permissions changed")
    require(info.st_uid == 0 and info.st_gid == 0, "fixture ownership changed")
    require(info.st_nlink == 1, "unexpected fixture hard link")
    return [info.st_dev, info.st_ino]


def mapping_and_mount(fixture):
    require(os.geteuid() == 0 and os.getegid() == 0, "initial root required")
    for name in ("uid_map", "gid_map"):
        values = pathlib.Path("/proc/self", name).read_text().split()
        require(values == ["0", "0", "4294967295"], "unexpected " + name)
    require(os.stat("/proc/self/ns/user").st_ino == os.stat("/proc/1/ns/user").st_ino,
            "fixture is not in the boot user namespace")
    mounts = [line.split() for line in pathlib.Path("/proc/self/mountinfo").read_text().splitlines()]
    rows = [row for row in mounts if row[4] == str(fixture)]
    require(len(rows) == 1, "missing or stacked fixture mount")
    row = rows[0]
    require(row[row.index("-") + 1] == "tmpfs", "fixture is not tmpfs")
    require({"noexec", "nosuid", "nodev"} <= set(row[5].split(",")),
            "unsafe fixture mount options")
    info = fixture.stat()
    require(info.st_uid == 0 and stat.S_IMODE(info.st_mode) == 0o700,
            "fixture directory ownership or permissions changed")


def roundtrip(path):
    absent(path)
    os.setxattr(path, ATTRIBUTE, CAP_A, os.XATTR_CREATE)
    require(os.getxattr(path, ATTRIBUTE) == CAP_A, "created metadata mismatch")
    os.setxattr(path, ATTRIBUTE, CAP_B, os.XATTR_REPLACE)
    require(os.getxattr(path, ATTRIBUTE) == CAP_B, "replaced metadata mismatch")
    os.removexattr(path, ATTRIBUTE)
    absent(path)
    require(path.read_bytes() == CONTENT, "roundtrip content changed")


def verify(state, held_fd=None):
    fixture = state / "fixture"
    mapping_and_mount(fixture)
    recorded = json.loads((state / "identity.json").read_text())
    for name in ("retained", "roundtrip"):
        path = fixture / name
        require(identity(path) == recorded[name], "fixture identity changed")
        require(path.read_bytes() == CONTENT, "fixture content changed")
    retained = fixture / "retained"
    require(os.getxattr(retained, ATTRIBUTE) == CAP_A, "retained metadata changed")
    if held_fd is not None:
        info = os.fstat(held_fd)
        require([info.st_dev, info.st_ino] == recorded["retained"],
                "held descriptor no longer identifies retained file")
        require(os.pread(held_fd, len(CONTENT) + 1, 0) == CONTENT,
                "held descriptor content changed")
        require(os.getxattr(held_fd, ATTRIBUTE) == CAP_A, "held metadata changed")
    roundtrip(fixture / "roundtrip")


def main(mode, state):
    fixture = state / "fixture"
    if mode == "prepare":
        mapping_and_mount(fixture)
        recorded = {}
        for name in ("retained", "roundtrip"):
            path = fixture / name
            fd = os.open(path, os.O_CREAT | os.O_EXCL | os.O_WRONLY, 0o600)
            with os.fdopen(fd, "wb") as stream:
                stream.write(CONTENT)
            recorded[name] = identity(path)
            roundtrip(path)  # Prove support; unsupported filesystems are failures.
        os.setxattr(fixture / "retained", ATTRIBUTE, CAP_A, os.XATTR_CREATE)
        with (state / "identity.json").open("x") as stream:
            json.dump(recorded, stream)
        verify(state)
    elif mode == "iterate":
        verify(state, held_fd=9)
    elif mode == "cleanup":
        verify(state)
        os.removexattr(fixture / "retained", ATTRIBUTE)
        absent(fixture / "retained")
        for name in ("retained", "roundtrip"):
            (fixture / name).unlink()
        require(list(fixture.iterdir()) == [], "fixture files remain")
    else:
        raise RuntimeError("unknown fixture mode")


if __name__ == "__main__":
    require(len(sys.argv) == 3, "expected mode and state directory")
    main(sys.argv[1], pathlib.Path(sys.argv[2]))
