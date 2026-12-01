"""Synthetic joined trees; execute the actual aggregator postBuild recipe."""

import os
from pathlib import Path
import subprocess
import sys
import tempfile


bash, script = sys.argv[1:]
version = "fixture-version"
dependencies = "kernel/base.ko:\nextra/zlast.ko:\nextra/afirst.ko:\n"


def snapshot(root):
    return {
        str(p.relative_to(root)): (p.lstat().st_mode, p.read_bytes())
        for p in root.rglob("*")
        if p.is_file()
    }


with tempfile.TemporaryDirectory() as directory:
    root = Path(directory)
    inputs = root / "inputs"
    inputs.mkdir()
    for name, contents in {
        "base.ko": b"base module",
        "zlast.ko": b"last module",
        "afirst.ko": b"first module",
        "modules.cer": b"base certificates\n",
        "zlast.ko.cer": b"Z certificate\n",
        "afirst.ko.cer": b"A certificate\n",
    }.items():
        (inputs / name).write_bytes(contents)
        (inputs / name).chmod(0o444)
    before = snapshot(inputs)

    def joined(name, base=False, sidecars=False):
        out = root / name
        modules = out / "lib/modules" / version
        (modules / "kernel").mkdir(parents=True)
        (modules / "extra").mkdir()
        (out / "etc/depmod.d").mkdir(parents=True)
        (out / "dependencies.fixture").write_text(dependencies)
        (modules / "modules.order").write_text("kernel/base.ko\n")
        (modules / "modules.builtin").write_text("builtin module\n")
        (modules / "modules.builtin.modinfo").write_bytes(b"builtin info\0")
        for name in ("base.ko", "zlast.ko", "afirst.ko"):
            target = modules / ("kernel" if name == "base.ko" else "extra") / name
            target.symlink_to(inputs / name)
        if base:
            (modules / "modules.cer").symlink_to(inputs / "modules.cer")
        if sidecars:
            for name in ("zlast.ko.cer", "afirst.ko.cer"):
                (modules / "extra" / name).symlink_to(inputs / name)
        return out, modules

    def run(name, out, succeeds=True, error=None):
        result = subprocess.run(
            [bash, "-e", script],
            env={**os.environ, "out": str(out)},
            text=True,
            capture_output=True,
        )
        assert (result.returncode == 0) == succeeds, (
            name, result.returncode, result.stdout, result.stderr
        )
        if error is not None:
            assert error in result.stdout + result.stderr, (name, result.stderr)
        assert snapshot(inputs) == before, f"{name}: modified module inputs"
        print(f"PASS {name}")

    out, modules = joined("legacy")
    run("writable legacy", out)
    assert (out / "depmod.called").exists()
    assert (modules / "modules.dep").read_text() == dependencies
    assert not (modules / "modules.cer").exists()
    assert (modules / "kernel/base.ko").read_bytes() == b"base module"
    assert (modules / "modules.builtin.modinfo").read_bytes() == b"builtin info\0"

    out, modules = joined("complete", base=True, sidecars=True)
    run("complete certificates", out)
    assert not (modules / "modules.cer").is_symlink()
    assert (modules / "modules.cer").read_bytes() == (
        b"base certificates\nZ certificate\nA certificate\n"
    )

    out, modules = joined("missing-sidecar", base=True, sidecars=True)
    (modules / "extra/afirst.ko.cer").unlink()
    run("missing required sidecar", out, succeeds=False, error="afirst.ko.cer")

    out, modules = joined("dangling-base")
    (modules / "modules.cer").symlink_to(inputs / "absent.cer")
    run("dangling base", out, succeeds=False, error="absent.cer")

    out, modules = joined("orphan-sidecars", sidecars=True)
    # Sidecars behind a joined directory symlink must also be detected.
    extra = modules / "extra"
    extra.rename(root / "linked-extra")
    extra.symlink_to(root / "linked-extra", target_is_directory=True)
    run("sidecars without base", out, succeeds=False, error="without modules.cer")

    out, modules = joined("readonly", base=True)
    readonly = root / "readonly-input"
    modules.rename(readonly)
    readonly.chmod(0o555)
    modules.symlink_to(readonly, target_is_directory=True)
    readonly_before = snapshot(readonly)
    run("readonly shortcut", out)
    assert not (out / "depmod.called").exists()
    assert snapshot(readonly) == readonly_before

    out = root / "no-modules"
    out.mkdir()
    run("no modules", out, error="No modules found.")

    out, modules = joined("two-versions")
    (modules.parent / "other-version").mkdir()
    run("inconsistent versions", out, succeeds=False, error="inconsistent kernel versions")
