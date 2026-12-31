''
  import base64
  import datetime
  import gzip
  import hashlib
  import json
  import os
  from pathlib import Path
  import re
  import stat
  import subprocess
  import sys
  import tempfile

  class Refusal(Exception):
      pass

  def require(condition, reason):
      if not condition:
          raise Refusal(reason)

  def read(stream, limit):
      data = stream.read(limit + 1)
      require(0 < len(data) <= limit, "empty-or-oversized-input")
      return data

  def read_file(path, limit):
      with path.open("rb") as stream:
          return read(stream, limit)

  def sha(data):
      return hashlib.sha256(data).hexdigest()

  def file_sha(path):
      # Bound the hashing of real boot inputs as well as proc/sysfs reads.
      require(path.is_file() and 0 < path.stat().st_size <= 64 * 1024**2, "file-size")
      with path.open("rb") as stream:
          return hashlib.file_digest(stream, "sha256").hexdigest()

  def local(path):
      return Path(options["root"] + path)

  def boot_id():
      identity = read_file(local("/proc/sys/kernel/random/boot_id"), 37)
      require(re.fullmatch(rb"[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}\n", identity)
              and identity != b"00000000-0000-0000-0000-000000000000\n", "boot-id")
      return identity[:-1].decode("ascii")

  def protected(path, kind, mode):
      info = path.lstat()
      require(kind(info.st_mode) and stat.S_IMODE(info.st_mode) == mode
              and info.st_uid == os.geteuid() and info.st_gid == os.getegid(), "receipt-permissions")

  def check_cmdline(generation):
      raw = read_file(local("/proc/cmdline"), 4096)
      require(re.fullmatch(rb"[A-Za-z0-9_.,=+/-]+(?: [A-Za-z0-9_.,=+/-]+)*\n", raw), "cmdline-syntax")
      # Permit only the direct boot defaults and known test inputs unrelated
      # to CPU features/mitigations. No aliases, quoting, or init overrides.
      allowed = {
          "init": {str(generation / "init").removeprefix(options["root"])},
          "console": {"ttyS0"}, "root": {"/dev/vda"}, "quiet": {None},
          "panic": {"-1"}, "net.ifnames": {"0"}, "cgroup.memory": {"nokmem"},
          "loglevel": {"4"}, "lsm": {"landlock,yama,bpf"},
          "apparmor": {"0"}, "security": {"none"}, "osctl.cgroupv": {"1", "2"},
          "floppy": {"off"}, "sched_proxy_exec": {"0", "1"}, "oops": {"panic"},
          "softlockup_panic": {"1"}, "hardlockup_panic": {"1"}, "hung_task_panic": {"1"},
      }
      # Closed native crashdump mode, bound in immutable ordinary options.
      # Do not accept general reservation syntax or widen dedicated boots.
      crash_defaults = {"crashkernel", "softlockup_panic", "nmi_watchdog"}
      if options["ordinaryCrashDump"]:
          allowed.update(crashkernel={"2048M"}, nmi_watchdog={"panic"})
      seen = set()
      for word in raw[:-1].decode("ascii").split(" "):
          key, sep, value = word.partition("=")
          require(key not in seen and (value if sep else None) in allowed.get(key, ()), "cmdline-input")
          seen.add(key)
      require({"console", "init", "root", "quiet", "panic"} <= seen, "cmdline-defaults")
      require(not options["ordinaryCrashDump"] or crash_defaults <= seen, "crashdump-defaults")

  def check_cpu(receipt, platform):
      cpus = local("/sys/devices/system/cpu")
      alias = read_file(cpus / "modalias", 4096)
      match = re.fullmatch(rb"cpu:type:x86,ven([0-9A-F]{4})fam([0-9A-F]{4})mod([0-9A-F]{4}):feature:((?:,[0-9A-F]{4})+)\n", alias)
      require(0 < len(alias) <= 3564 and match, "cpu-modalias-format")
      vendor, family, model = (int(field, 16) for field in match.groups()[:3])
      vendor_id = {0: "GenuineIntel", 2: "AuthenticAMD"}.get(vendor)
      indexes = [int(field, 16) for field in match[4][1:].split(b",")]
      receipt["modalias"] = alias[:-1].decode("ascii")
      require(indexes == sorted(set(indexes)) and indexes[-1] <= 703, "cpu-modalias-order")

      with local("/proc/cpuinfo").open("rb") as stream:
          first_cpu = stream.read(16 * 1024).partition(b"\n\n")
      require(first_cpu[1], "cpuinfo-record")
      info = first_cpu[0].decode("ascii")
      pairs = [tuple(part.strip() for part in line.split(":", 1)) for line in info.splitlines()]
      cpu = dict(pairs)
      require(len(cpu) == len(pairs) and cpu.get("processor") == "0" and vendor_id is not None
              and (cpu.get("vendor_id"), cpu.get("cpu family"), cpu.get("model"))
              == (vendor_id, str(family), str(model)) and family != 0
              and {"fpu", "lm", "hypervisor"}.issubset(cpu["flags"].split()), "cpu-platform")
      bugs = set(cpu["bugs"].split())
      retbleed = read_file(cpus / "vulnerabilities/retbleed", 128).decode("ascii")
      its = read_file(cpus / "vulnerabilities/indirect_target_selection", 128).decode("ascii")
      receipt.update(retbleed=retbleed.removesuffix("\n"), its=its.removesuffix("\n"))
      require(read_file(cpus / "modalias", 4096) == alias, "cpu-modalias-changed")
      require(371 not in indexes, "call-depth-active")
      require({0, 61, 159}.issubset(indexes) and indexes[-1] > 371, "cpu-modalias-witnesses")
      retbleed_known = {"Vulnerable\n", "Mitigation: IBRS\n", "Mitigation: Enhanced IBRS\n"}
      if vendor == 2:
          retbleed_known |= {
              f"Mitigation: {mode}; SMT {smt}\n"
              for mode in ("untrained return thunk", "IBPB")
              for smt in ("disabled", "enabled with STIBP protection", "vulnerable")
          }
      its_known = {
          "Vulnerable\n", "Mitigation: Vulnerable, KVM: Not affected\n",
          "Mitigation: Aligned branch/return thunks\n",
      }
      require(retbleed in (retbleed_known if "retbleed" in bugs else {"Not affected\n"}), "retbleed-status")
      require(its in (its_known if "its" in bugs else {"Not affected\n"}), "its-status")
      require(platform is None or {"amd": 2, "intel": 0}.get(platform) == vendor, "row-platform")
      # Use the same guest hypervisor observation as the generic suite; the
      # CPU modalias hypervisor bit alone does not identify KVM.
      facts = json.loads(subprocess.check_output([options["lscpu"], "--json"], timeout=2,
                         env=dict(os.environ, LC_ALL="C")))["lscpu"]
      hypervisor = [field["data"] for field in facts if field["field"] == "Hypervisor vendor:"]
      require(hypervisor == ["KVM"], "hypervisor-vendor")
      receipt["hypervisor"] = hypervisor[0]

  def check_identity(contract):
      version = contract["version"]
      require(os.uname().machine == "x86_64"
              and read_file(local("/proc/sys/kernel/osrelease"), 128) == (version + "\n").encode("ascii"), "uname")
      booted = local("/run/booted-system")
      generation = booted.resolve(strict=True)
      require(booted.is_symlink() and generation.is_dir() and generation.parent == local("/nix/store"), "booted-generation")
      image = (generation / "kernel").resolve(strict=True)
      require(options["kernelImage"] == contract["image"] and image == local(contract["image"])
              and file_sha(image) == contract["imageSha256"], "kernel-image")
      require(sha(read_file(local("/sys/kernel/notes"), 64 * 1024)) == contract["notesSha256"], "kernel-notes")
      with gzip.open(local("/proc/config.gz"), "rb") as stream:
          require(sha(read(stream, 512 * 1024)) == contract["configSha256"], "kernel-config")
      tree = (generation / "kernel-modules/lib/modules" / version).resolve(strict=True)
      require(tree.is_dir() and tree.is_relative_to(local("/nix/store")), "module-tree")
      for relative, expected in contract["modules"].items():
          native = (tree / relative).resolve(strict=True)
          require(native == local(contract["nativeModuleTree"]) / relative
                  and file_sha(native) == expected, "native-module")
          # Check kmod's lookup in the booted aggregate, not just the presence
          # of the expected file beside a possible higher-priority override.
          command = [options["modinfo"], "-b", str(generation / "kernel-modules"),
                     "-k", version, "-n", native.name.removesuffix(".ko.xz")]
          selected = subprocess.check_output(command, timeout=2).decode("ascii")
          require(re.fullmatch(r"[^\r\n]+\n", selected)
                  and Path(selected[:-1]).resolve(strict=True) == native, "native-module-lookup")
      check_cmdline(generation)
      return {"generation": str(generation), "image": str(image), "moduleTree": str(tree)}

  def check_stack(contract, binding):
      alldigits = r"[0-9a-f]"
      require(re.fullmatch(alldigits + "{40}", binding["sourceRevision"])
              and binding["sourceRevision"] == options["sourceRevision"]
              and binding["flakeLockSha256"] == options["lockSha256"], "source-or-lock")
      for name in ("plan", "capture"):
          require(file_sha(Path(options[name + "File"])) == binding[name + "Sha256"], name + "-hash")
      version, build = contract["version"], contract["build"]
      members = binding["members"]
      releases = binding["releases"]
      require(version == binding["kernel"] and build == binding["build"] == options["kernelBuild"]
              and 1 <= len(releases) <= 4 and releases == [member["release"] for member in members]
              and releases == [f"{version}.{index}" for index in range(1, len(releases) + 1)]
              and binding["set"] == releases[-1], "stack-binding")
      require((binding["row"] is None and binding["platform"] is None)
              or (re.fullmatch(r"[A-Za-z0-9_.-]{1,128}", binding["row"] or "")
                  and binding["platform"] in ("amd", "intel")), "row-binding")
      require(not any(local("/sys/kernel/livepatch").iterdir()), "pre-existing-livepatch")
      for member in members:
          name, producer, module = (member[key] for key in ("moduleName", "producer", "module"))
          require(re.fullmatch(r"[A-Za-z0-9_]{1,63}", name)
                  and member["targetId"] == contract["target"]
                  and member["sourceRevision"] == binding["sourceRevision"]
                  and re.fullmatch(r"/nix/store/[a-z0-9]{32}-[A-Za-z0-9+_.-]+", producer)
                  and module == f"{producer}/lib/modules/{version}/extra/{name}.ko", "member-binding")
          try:
              local("/sys/module/" + name).lstat()
          except FileNotFoundError:
              pass
          else:
              raise Refusal("pre-existing-member")
          path = local(module)
          require(path.resolve(strict=True) == path and file_sha(path) == member["moduleSha256"], "member-bytes")

  def utc():
      return datetime.datetime.now(datetime.timezone.utc).isoformat(timespec="seconds")

  def encode(receipt):
      return json.dumps(receipt, sort_keys=True, separators=(",", ":")).encode("ascii")

  binding_keys = ("planSha256", "captureSha256", "set", "row", "platform", "sourceRevision", "flakeLockSha256")

  def read_binding():
      raw = read_file(Path(options["bindingFile"]), 64 * 1024)
      require(sha(raw) == options["bindingSha256"], "binding-hash")
      return json.loads(raw)

  def emit(receipt):
      print("LIVEPATCH-ELIGIBILITY-V1 " + base64.b64encode(encode(receipt)).decode("ascii"), flush=True)

  def admit(path):
      receipt = {"binding": options["bindingSha256"], "boot": "unknown", "utc": utc()}
      pending = None
      try:
          require(options["root"] or (os.geteuid(), os.getegid()) == (0, 0), "guard-owner")
          receipt["boot"] = boot_id()
          path.parent.mkdir(mode=0o700, exist_ok=True)
          protected(path.parent, stat.S_ISDIR, 0o700)
          path.unlink(missing_ok=True)
          binding = read_binding()
          receipt.update({key: binding[key] for key in binding_keys})
          contract = options["contract"]
          check_stack(contract, binding)
          require(type(options["ordinaryCrashDump"]) is bool
                  and (not options["ordinaryCrashDump"]
                       or (binding["row"] is None and binding["platform"] is None)), "crashdump-mode")
          receipt.update(check_identity(contract))
          check_cpu(receipt, binding["platform"])
          require(boot_id() == receipt["boot"], "boot-changed")
          receipt["decision"] = "admit"
          with tempfile.NamedTemporaryFile(dir=path.parent, delete=False) as out:
              pending = Path(out.name)
              out.write(encode(receipt))
              os.fchmod(out.fileno(), 0o400)
          pending.replace(path)
          return 0
      except (Refusal, OSError, ValueError, KeyError, TypeError, subprocess.SubprocessError) as error:
          for stale in (pending, path):
              if stale is not None:
                  try:
                      stale.unlink(missing_ok=True)
                  except OSError as cleanup_error:
                      receipt["cleanup"] = type(cleanup_error).__name__
          reason = str(error) if isinstance(error, Refusal) else type(error).__name__
          emit(dict(receipt, decision="refuse", reason=reason))
          return 42

  def verify(path, expected):
      require(expected == options["bindingSha256"], "unexpected-binding")
      protected(path.parent, stat.S_ISDIR, 0o700)
      protected(path, stat.S_ISREG, 0o400)
      before = boot_id()
      raw = read_file(path, 8192)
      receipt = json.loads(raw)
      binding = read_binding()
      require(raw == encode(receipt) and set(receipt) == {
          *binding_keys, "binding", "boot", "utc", "generation", "image", "moduleTree",
          "modalias", "retbleed", "its", "hypervisor", "decision",
      } and receipt["decision"] == "admit" and receipt["binding"] == expected
          and all(receipt[key] == binding[key] for key in binding_keys)
          and before == receipt["boot"] == boot_id(), "no-current-admission")
      return receipt

  def main():
      path = local(options["receipt"])
      if sys.argv[2:] == ["admit"]:
          return admit(path)
      if len(sys.argv) == 4 and sys.argv[2] in ("verify", "report"):
          receipt = verify(path, sys.argv[3])
          if sys.argv[2] == "report":
              emit(receipt)
          return 0
      return 2

  try:
      options = json.loads(read_file(Path(sys.argv[1]), 64 * 1024))
      sys.exit(main())
  except (Refusal, OSError, ValueError, KeyError, TypeError) as error:
      reason = str(error) if isinstance(error, Refusal) else type(error).__name__
      print(f"Livepatch eligibility receipt unavailable: {reason}", file=sys.stderr)
      sys.exit(1)
''
