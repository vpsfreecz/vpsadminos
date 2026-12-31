{ pkgs }:

let
  eligibility = import ./livepatch-eligibility.nix { inherit (pkgs) lib; };
  root = "/tmp/vpsadminos-livepatch-eligibility-check";
  version = eligibility.version;
  kernel = "/nix/store/00000000000000000000000000000000-fixture-kernel";
  kernelImage = "${kernel}/bzImage";
  nativeModuleTree = "${kernel}/lib/modules/${version}";
  modulePath = "kernel/fs/nfsd/nfsd.ko.xz";
  producer = "/nix/store/11111111111111111111111111111111-fixture-livepatch";
  sourceRevision = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
  bytes = "eligibility fixture\n";
  fileSha256 = builtins.hashString "sha256" bytes;
  release = "${version}.1";
  baseInput = {
    planSet = {
      id = release;
      kernelVersion = version;
      targetRequirements.kernelBuildRevision = 1;
      members = [ { inherit release; } ];
    };
    capturedSet.members = [
      {
        inherit release;
        identity = {
          inherit producer sourceRevision;
          module = "${producer}/lib/modules/${version}/extra/lp_fixture.ko";
          moduleName = "lp_fixture";
          moduleSha256 = fileSha256;
          targetId = "configured-6-12-48-6847b258af51";
        };
      }
    ];
    bindings = {
      inherit sourceRevision;
      planSha256 = fileSha256;
      captureSha256 = fileSha256;
      flakeLockSha256 = fileSha256;
    };
  };
  dedicatedInput = eligibility.qualificationInput (
    baseInput
    // {
      row = {
        rowId = "synthetic-failure-recovery";
        platform.id = "intel";
      };
    }
  );
  guardFor =
    input: ordinaryCrashDump:
    eligibility.make {
      inherit
        pkgs
        input
        kernelImage
        sourceRevision
        ordinaryCrashDump
        ;
      kernelBuild = 1;
      planFile = pkgs.writeText "synthetic-eligibility-plan" bytes;
      captureFile = pkgs.writeText "synthetic-eligibility-capture" bytes;
      test = {
        inherit root;
        lockSha256 = fileSha256;
        modinfo = pkgs.writeShellScript "synthetic-eligibility-modinfo" ''
          test "$#" -eq 6 && test "$1" = -b && test "$3" = -k &&
            test "$4" = ${version} && test "$5" = -n && test "$6" = nfsd || exit 1
          printf '%s\n' "$2/lib/modules/${version}/${modulePath}"
        '';
        lscpu = pkgs.writeShellScript "synthetic-eligibility-lscpu" ''
          test "$#" -eq 1 && test "$1" = --json || exit 1
          ${pkgs.coreutils}/bin/cat '${root}/lscpu.json'
        '';
        # Stop the fixture at the refusal loop without waiting for VM teardown.
        stop = "exit 93";
        contract = {
          inherit nativeModuleTree;
          image = kernelImage;
          imageSha256 = fileSha256;
          notesSha256 = fileSha256;
          configSha256 = fileSha256;
          modules.${modulePath} = fileSha256;
        };
      };
    };
  ordinary = guardFor baseInput false;
  dedicated = guardFor dedicatedInput false;
  crashDump = guardFor baseInput true;
  rejectedMode = input: mode: !(builtins.tryEval (guardFor input mode).beforeLoad).success;
  bootScript =
    guard: callback:
    pkgs.writeShellScript "synthetic-eligibility-${callback}" ''
      ${guard.beforeLoad}
      printf '%s\n' '${callback}'
    '';
  # Catalog metadata drives the fixture, never the reader's independent cap.
  # A new tip must exercise this real admission path and expose a stale cap.
  releases = map (unit: unit.batch.release) (
    builtins.filter (unit: unit.batch.kernelVersion == version) (
      import ../../../os/livepatches/batches { inherit (pkgs) lib; }
    )
  );
  stackInput =
    planned: captured: tip:
    baseInput
    // {
      planSet = baseInput.planSet // {
        id = tip;
        members = map (release: { inherit release; }) planned;
      };
      capturedSet.members = pkgs.lib.imap0 (
        index: release:
        let
          producer = "/nix/store/33333333333333333333333333333333-fixture-livepatch-${toString index}";
          moduleName = "lp_fixture_${toString index}";
        in
        {
          inherit release;
          identity = (builtins.head baseInput.capturedSet.members).identity // {
            inherit producer moduleName;
            module = "${producer}/lib/modules/${version}/extra/${moduleName}.ko";
          };
        }
      ) captured;
    };
  stack = stackInput releases releases (pkgs.lib.last releases);
  dedicatedStack = eligibility.qualificationInput (
    stack
    // {
      row = {
        rowId = "synthetic-full-stack";
        platform.id = "intel";
      };
    }
  );
  describe =
    input: callback:
    let
      guard = guardFor input false;
    in
    {
      script = bootScript guard callback;
      verify = guard.verify;
      digest = eligibility.digest input;
    };
  five = builtins.genList (index: "${version}.${toString (index + 1)}") 5;
  gapped = [
    "${version}.1"
    "${version}.2"
    "${version}.4"
  ];
  duplicated = [
    "${version}.1"
    "${version}.2"
    "${version}.2"
    "${version}.4"
  ];
  reordered = [
    "${version}.2"
    "${version}.1"
    "${version}.3"
    "${version}.4"
  ];
  stackFixtures = pkgs.writeText "livepatch-eligibility-stack-fixtures.json" (
    builtins.toJSON {
      inherit releases;
      modules =
        map (member: member.identity.module)
          (stackInput five five (pkgs.lib.last five)).capturedSet.members;
      ordinary = describe stack "manager";
      dedicated = describe dedicatedStack "shell-and-adapter";
      negatives = map (input: describe input "must-not-run") [
        (stackInput [ ] [ ] (pkgs.lib.last releases))
        (stackInput five five (pkgs.lib.last five))
        (stackInput releases (pkgs.lib.reverseList releases) (pkgs.lib.last releases))
        (stackInput releases (pkgs.lib.init releases) (pkgs.lib.last releases))
        (stackInput gapped gapped (pkgs.lib.last gapped))
        (stackInput duplicated duplicated (pkgs.lib.last duplicated))
        (stackInput reordered reordered (pkgs.lib.last reordered))
        (stackInput releases releases "${version}.3")
      ];
    }
  );
  fixtures = pkgs.writeText "livepatch-eligibility-fixtures.py" ''
    import base64
    import gzip
    import json
    from pathlib import Path
    import shutil
    import subprocess
    import sys

    root = Path("${root}")
    cpu = root / "sys/devices/system/cpu"
    alias = cpu / "modalias"
    cmdline = root / "proc/cmdline"
    receipt = root / "run/livepatch-eligibility/receipt.json"
    boot_id = root / "proc/sys/kernel/random/boot_id"
    generation = "/nix/store/22222222222222222222222222222222-fixture-generation"
    module = "${producer}/lib/modules/${version}/extra/lp_fixture.ko"
    ordinary, dedicated, crash_dump, verify, crash_verify, stack_file = sys.argv[1:]
    stack = json.loads(Path(stack_file).read_bytes())
    digest = "${eligibility.digest dedicatedInput}"
    boot_a = "11111111-1111-4111-8111-111111111111"
    boot_b = "22222222-2222-4222-8222-222222222222"
    payload = ${builtins.toJSON bytes}.encode("ascii")
    amd = "cpu:type:x86,ven0002fam0019mod0021:feature:,0000,003D,009F,0174\n"
    intel = "cpu:type:x86,ven0000fam0006mod0055:feature:,0000,003D,009F,0174\n"
    defaults = f"console=ttyS0 init={generation}/init root=/dev/vda net.ifnames=0 quiet panic=-1"
    native_defaults = defaults + " cgroup.memory=nokmem loglevel=4 lsm=landlock,yama,bpf"
    crash_args = ("crashkernel=2048M", "softlockup_panic=1", "nmi_watchdog=panic")
    crash_cmdline = native_defaults + " " + " ".join(crash_args)

    def write(path, data):
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_bytes(data if isinstance(data, bytes) else data.encode("ascii"))

    def prepare(is_amd):
        shutil.rmtree(root, ignore_errors=True)
        for path in ("${kernelImage}", "/sys/kernel/notes", "${nativeModuleTree}/${modulePath}", module, *stack["modules"]):
            write(root / path[1:], payload)
        (root / "sys/kernel/livepatch").mkdir()
        (root / "sys/module").mkdir()
        gen = root / generation[1:]
        gen.mkdir()
        (gen / "kernel").symlink_to(root / "${kernelImage}"[1:])
        (gen / "kernel-modules").symlink_to(root / "${kernel}"[1:])
        (root / "run").mkdir()
        (root / "run/booted-system").symlink_to(gen)
        write(root / "proc/config.gz", gzip.compress(payload))
        write(root / "proc/sys/kernel/osrelease", "${version}\n")
        write(boot_id, boot_a + "\n")
        write(cmdline, defaults + "\n")
        write(alias, amd if is_amd else intel)
        vendor, family, model = ("AuthenticAMD", 25, 33) if is_amd else ("GenuineIntel", 6, 85)
        write(root / "proc/cpuinfo", f"processor : 0\nvendor_id : {vendor}\n"
              f"cpu family : {family}\nmodel : {model}\nflags : fpu lm hypervisor\nbugs :\n\n")
        write(root / "lscpu.json", '{"lscpu":[{"field":"Hypervisor vendor:","data":"KVM"}]}')
        for name in ("retbleed", "indirect_target_selection"):
            write(cpu / "vulnerabilities" / name, "Not affected\n")

    def run(script, callback, reason=None, boot=boot_a):
        result = subprocess.run([script], capture_output=True, text=True, timeout=8)
        lines = result.stdout.splitlines()
        assert lines[0].startswith("LIVEPATCH-ELIGIBILITY-V1 "), result
        data = json.loads(base64.b64decode(lines[0].split(" ")[1], validate=True))
        assert data["boot"] == boot, data
        if reason is None:
            assert result.returncode == 0 and lines[1:] == [callback], result
            assert data["decision"] == "admit" and json.loads(receipt.read_bytes()) == data
        else:
            assert result.returncode == 93 and len(lines) == 1, result
            assert (data["decision"], data["reason"]) == ("refuse", reason), data
            assert not receipt.is_file()
        return data

    def verified(binding=digest, script=verify):
        return subprocess.run([script, binding], capture_output=True, timeout=8).returncode == 0

    prepare(True)
    assert not verified()
    run(ordinary, "manager")
    assert not verified()  # A receipt scoped to a different path cannot be reused.
    prepare(False)
    run(dedicated, "shell-and-adapter")
    assert verified() and not verified("0" * 64)
    receipt.chmod(0o600)
    assert not verified()
    receipt.chmod(0o400)
    assert verified()
    write(boot_id, boot_b + "\n")
    assert not verified()
    write(alias, intel.replace(",0174", ",0173,0174"))
    run(dedicated, None, "call-depth-active", boot_b)  # No positive state survives pass -> refusal.
    assert not verified()

    ordinary_digest = "${eligibility.digest baseInput}"
    def crash_verified():
        return verified(ordinary_digest, crash_verify)

    prepare(False)
    write(cmdline, crash_cmdline + "\n")
    run(crash_dump, "manager")
    assert crash_verified()
    write(boot_id, boot_b + "\n")
    assert not crash_verified()
    write(cmdline, native_defaults + "\n")
    run(crash_dump, None, "crashdump-defaults", boot_b)
    assert not crash_verified()  # A previous boot's admission is removed on refusal.
    write(cmdline, crash_cmdline + "\n")
    run(crash_dump, "manager", boot=boot_b)
    assert crash_verified()  # A clean new admission recovers without stale state.

    for missing in crash_args:
        prepare(False)
        write(cmdline, native_defaults + " " + " ".join(a for a in crash_args if a != missing) + "\n")
        run(crash_dump, None, "crashdump-defaults")
    for duplicate in crash_args:
        prepare(False)
        write(cmdline, crash_cmdline + " " + duplicate + "\n")
        run(crash_dump, None, "cmdline-input")
    for original, replacement in (
        ("crashkernel=2048M", "crashkernel=4096M"),
        ("crashkernel=2048M", "crashkernel=2G"),
        ("crashkernel=2048M", "crashkernel=2048M,high"),
        ("crashkernel=2048M", "crash_kernel=2048M"),
        ("nmi_watchdog=panic", "nmi_watchdog=1"),
        ("nmi_watchdog=panic", "nmi-watchdog=panic"),
        ("softlockup_panic=1", "softlockup_panic=0"),
        ("softlockup_panic=1", "softlockup-panic=1"),
        ("crashkernel=2048M", '"crashkernel=2048M"'),
    ):
        prepare(False)
        write(cmdline, crash_cmdline.replace(original, replacement) + "\n")
        run(crash_dump, None, "cmdline-syntax" if '"' in replacement else "cmdline-input")
    for arg in ("mitigations=off", "retbleed=stuff", "clearcpuid=371"):
        prepare(False)
        write(cmdline, crash_cmdline + " " + arg + "\n")
        run(crash_dump, None, "cmdline-input")
    for script in (ordinary, dedicated):
        for args in ("crashkernel=2048M", "nmi_watchdog=panic", "crashkernel=2048M nmi_watchdog=panic",
                     " ".join(crash_args)):
            prepare(False)
            write(cmdline, native_defaults + " " + args + "\n")
            run(script, None, "cmdline-input")
    prepare(False)
    write(cmdline, crash_cmdline + "\n")
    write(alias, intel.replace(",0174", ",0173,0174"))
    run(crash_dump, None, "call-depth-active")
    prepare(False)
    write(cmdline, crash_cmdline + "\n")
    write(root / "${kernelImage}"[1:], b"other kernel")
    run(crash_dump, None, "kernel-image")

    for raw, reason in (
        (amd[:-1], "cpu-modalias-format"),
        (amd.lower(), "cpu-modalias-format"),
        (amd.replace(",0174", ""), "cpu-modalias-witnesses"),
        (amd.replace(",0174", ",0174,0174"), "cpu-modalias-order"),
        (amd.replace(",0174", ",0001"), "cpu-modalias-order"),
        (amd.replace(",0174", ",02C0"), "cpu-modalias-order"),
        (amd.replace("ven0002", "ven0001"), "cpu-platform"),
    ):
        prepare(True)
        write(alias, raw)
        run(ordinary, None, reason)
    for arg in ("retbleed=stuff", "retbleed=stuff,force", "indirect_target_selection=stuff",
                "indirect-target-selection=stuff", "clearcpuid=371", "mitigations=off", "quiet",
                '"retbleed=stuff"'):
        prepare(False)
        write(cmdline, defaults + " " + arg + "\n")
        run(dedicated, None, "cmdline-syntax" if arg.startswith('"') else "cmdline-input")
    for path, replacement, reason in (
        (root / "${kernelImage}"[1:], b"other kernel", "kernel-image"),
        (root / "${nativeModuleTree}/${modulePath}"[1:], b"other native module", "native-module"),
        (root / module[1:], b"other livepatch", "member-bytes"),
        (cpu / "vulnerabilities/retbleed", "Mitigation: Stuffing\n", "retbleed-status"),
        (cpu / "vulnerabilities/indirect_target_selection", "Mitigation: Retpolines, Stuffing RSB\n", "its-status"),
        (cpu / "vulnerabilities/indirect_target_selection", "unexpected\n", "its-status"),
        (root / "lscpu.json", '{"lscpu":[{"field":"Hypervisor vendor:","data":"TCG"}]}', "hypervisor-vendor"),
    ):
        prepare(True)
        write(path, replacement)
        run(ordinary, None, reason)
    prepare(True)
    run(dedicated, None, "row-platform")
    prepare(True)
    (root / "sys/kernel/livepatch/lp_fixture").mkdir()
    run(ordinary, None, "pre-existing-livepatch")
    prepare(True)
    alias.unlink()
    run(dedicated, None, "FileNotFoundError")
    prepare(True)
    receipt.parent.mkdir(mode=0o700)
    receipt.mkdir()
    run(ordinary, None, "IsADirectoryError")
    prepare(True)
    (receipt.parent / "interrupted-admit").parent.mkdir(mode=0o700)
    write(receipt.parent / "interrupted-admit", "partial write")
    assert not verified()
    write(alias, amd.replace(",0174", ",0173,0174"))
    run(ordinary, None, "call-depth-active")

    # Execute the generated production guard, not a copied stack predicate.
    full = stack["dedicated"]
    ordinary_full = stack["ordinary"]
    tip = stack["releases"][-1]
    for fixture, is_amd, callback, row, platform in (
        (full, False, "shell-and-adapter", "synthetic-full-stack", "intel"),
        (ordinary_full, True, "manager", None, None),
    ):
        prepare(is_amd)
        assert not verified(fixture["digest"], fixture["verify"])
        data = run(fixture["script"], callback)
        assert (data["set"], data["row"], data["platform"], data["binding"]) == (
            tip, row, platform, fixture["digest"]), data
        assert receipt.stat().st_mode & 0o777 == 0o400
        assert receipt.parent.stat().st_mode & 0o777 == 0o700
        assert verified(fixture["digest"], fixture["verify"])
        assert not verified("0" * 64, fixture["verify"])
        assert not verified(digest, fixture["verify"])

    prepare(False)
    run(full["script"], "shell-and-adapter")
    fourth = root / stack["modules"][3][1:]
    write(fourth, b"corrupt fourth livepatch")
    run(full["script"], None, "member-bytes")
    assert not verified(full["digest"], full["verify"])
    write(fourth, payload)
    run(full["script"], "shell-and-adapter")
    assert verified(full["digest"], full["verify"])

    for fixture in stack["negatives"]:
        prepare(True)
        run(ordinary_full["script"], "manager")
        run(fixture["script"], None, "stack-binding")
        assert not verified(fixture["digest"], fixture["verify"])
        assert not verified(ordinary_full["digest"], ordinary_full["verify"])
  '';
in
assert rejectedMode baseInput "true";
assert rejectedMode baseInput 1;
assert rejectedMode baseInput null;
assert rejectedMode dedicatedInput true;
assert rejectedMode (baseInput // { row = "unexpected-row"; }) true;
assert rejectedMode (baseInput // { platform = "intel"; }) true;
''
  ${pkgs.python3}/bin/python3 -I ${fixtures} ${bootScript ordinary "manager"} \
    ${bootScript dedicated "shell-and-adapter"} ${bootScript crashDump "manager"} \
    ${dedicated.verify} ${crashDump.verify} ${stackFixtures}
''
