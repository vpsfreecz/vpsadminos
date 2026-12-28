{ pkgs }:

let
  workload = pkgs.writeTextFile {
    name = "livepatch-generic-workload";
    destination = "/bin/livepatch-generic-workload";
    executable = true;
    text = ''
      #!${pkgs.python3}/bin/python3

      import hashlib
      import json
      import os
      import shutil
      import signal
      import socket
      import stat
      import subprocess
      import sys
      import time
      import traceback
      import uuid
      from pathlib import Path

      STATE = Path("/run/livepatch-generic-workload")
      TREE = Path("/tmp/livepatch-generic-workload")
      CGROUP = Path("/sys/fs/cgroup/livepatch-generic-workload")
      TRUE = "${pkgs.coreutils}/bin/true"
      DIMENSIONS = (
          "cpu",
          "scheduler",
          "forkExec",
          "cgroupMigration",
          "loopbackNetwork",
          "filesystemIntegrity",
      )


      def fail(message):
          raise RuntimeError(message)


      def diagnostic(message):
          try:
              print(f"livepatch-generic-workload: {message}", file=sys.stderr)
          except BaseException:
              pass


      def diagnostic_error(label, error):
          try:
              diagnostic(f"{label}: {type(error).__name__}: {error}")
          except BaseException:
              pass


      def startup_failure(error, records):
          traceback.print_exception(type(error), error, error.__traceback__, file=sys.stderr)
          diagnostic("startup expected identities: " + json.dumps(records, sort_keys=True))
          remaining = 128 * 1024
          directory = os.open(STATE, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
          try:
              names = ["pids.json"] + [
                  name for dimension in DIMENSIONS
                  for name in (f"error.{dimension}", f"{dimension}.log")
              ]
              for name in names:
                  try:
                      descriptor = os.open(
                          name, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=directory
                      )
                      try:
                          metadata = os.fstat(descriptor)
                          if not stat.S_ISREG(metadata.st_mode):
                              diagnostic(f"startup file {name}: refused nonregular file")
                              continue
                          limit = min(8192, remaining)
                          os.lseek(descriptor, max(0, metadata.st_size - limit), os.SEEK_SET)
                          data = os.read(descriptor, limit)
                      finally:
                          os.close(descriptor)
                      remaining -= len(data)
                      payload = data.decode("utf-8", errors="replace").encode("utf-8")[-limit:].decode(
                          "utf-8", errors="ignore"
                      )
                      diagnostic(
                          f"startup file {name}: bytes={len(data)} truncated={metadata.st_size > len(data)}\n"
                          + payload
                      )
                  except Exception as capture_error:
                      diagnostic_error(f"startup file {name}: unavailable", capture_error)
          finally:
              os.close(directory)


      def atomic_write(path, value):
          temporary = path.with_name(f".{path.name}.{os.getpid()}")
          with open(temporary, "w", encoding="utf-8") as handle:
              handle.write(value)
              handle.flush()
              os.fsync(handle.fileno())
          os.replace(temporary, path)


      def process_stat(pid):
          raw = Path(f"/proc/{pid}/stat").read_text(encoding="utf-8")
          prefix, tail = raw.rsplit(")", 1)
          recorded_pid, _comm = prefix.split("(", 1)
          fields = tail.split()
          if len(fields) < 20 or fields[0] not in "RSDZTWtXxKWPIN" or len(fields[0]) != 1:
              fail("malformed process stat")
          return {
              "pid": int(recorded_pid),
              "state": fields[0],
              "pgid": int(fields[2]),
              "startTime": int(fields[19]),
          }


      def process_start_time(pid):
          return process_stat(pid)["startTime"]


      def process_state(dimension, entry):
          pid = entry["pid"]

          def foreign(stage, observed, command=None):
              try:
                  diagnostic("worker identity mismatch: " + json.dumps({
                      "dimension": dimension,
                      "stage": stage,
                      "expected": entry,
                      "observed": observed,
                      "commandRead": command is not None,
                      "workerToken": None if command is None else b"worker" in command,
                      "dimensionToken": None if command is None else dimension.encode("ascii") in command,
                  }, sort_keys=True))
              except BaseException:
                  pass
              return "foreign"

          def matches(observed):
              return (
                  observed["pid"] == pid == entry["pgid"] == observed["pgid"]
                  and observed["startTime"] == entry["startTime"]
              )

          try:
              observed = process_stat(pid)
              if not matches(observed):
                  return foreign("first-stat", observed)
              if observed["state"] in ("Z", "X"):
                  return "exited"
              command_bytes = Path(f"/proc/{pid}/cmdline").read_bytes()
              command = command_bytes.split(b"\0")
              observed = process_stat(pid)
          except (FileNotFoundError, ProcessLookupError):
              return "gone"
          if not matches(observed):
              return foreign("second-stat", observed, command)
          if observed["state"] in ("Z", "X"):
              return "exited"
          # An exiting task can lose its command bytes before stat reports Z/X.
          # Matching identity alone does not establish ownership or disappearance.
          if command_bytes == b"":
              return "unresolved"
          expected = [b"worker", dimension.encode("ascii")]
          return "owned" if all(token in command for token in expected) else foreign("command", observed, command)


      def require_owner():
          owner = STATE / "owner.json"
          if owner.is_symlink() or not owner.is_file():
              fail("owner record is missing")
          value = json.loads(owner.read_text(encoding="utf-8"))
          if sorted(value) != ["schemaVersion", "token"] or value["schemaVersion"] != 1:
              fail("owner record is malformed")
          if not isinstance(value["token"], str) or not value["token"]:
              fail("owner token is malformed")
          return value


      def load_pids():
          path = STATE / "pids.json"
          if path.is_symlink() or not path.is_file():
              fail("worker identity record is missing")
          value = json.loads(path.read_text(encoding="utf-8"))
          if sorted(value) != sorted(DIMENSIONS):
              fail("worker identity set is incomplete")
          for dimension, entry in value.items():
              if sorted(entry) != ["pgid", "pid", "startTime"]:
                  fail(f"worker identity is malformed: {dimension}")
              if not all(isinstance(entry[key], int) and entry[key] > 0 for key in entry):
                  fail(f"worker identity is invalid: {dimension}")
          return value


      def counter_path(dimension):
          return STATE / "counters" / dimension


      def publish_counter(dimension, value):
          atomic_write(counter_path(dimension), f"{value}\n")


      def stopped():
          return (STATE / "stop").exists()


      def run_cpu(count):
          value = b"vpsAdminOS livepatch generic CPU workload"
          for _ in range(1024):
              value = hashlib.sha256(value).digest()
          return count + 1


      def run_scheduler(count):
          for _ in range(4096):
              os.sched_yield()
          return count + 1


      def run_fork_exec(count):
          subprocess.run(
              [TRUE],
              check=True,
              stdin=subprocess.DEVNULL,
              stdout=subprocess.DEVNULL,
              stderr=subprocess.DEVNULL,
          )
          return count + 1


      def run_cgroup_migration(count):
          target = CGROUP / ("a" if count % 2 == 0 else "b") / "cgroup.procs"
          pid = str(os.getpid())
          target.write_text(f"{pid}\n", encoding="ascii")
          if pid not in target.read_text(encoding="ascii").splitlines():
              fail("cgroup migration membership mismatch")
          return count + 1


      def receive_exact(connection, length):
          received = bytearray()
          while len(received) < length:
              chunk = connection.recv(length - len(received))
              if not chunk:
                  fail("loopback connection closed before complete payload")
              received.extend(chunk)
          return bytes(received)


      def run_loopback_network(count):
          payload = f"livepatch-loopback-{count}".encode("ascii")
          with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as listener:
              listener.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
              listener.bind(("127.0.0.1", 0))
              listener.listen(1)
              with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as client:
                  client.settimeout(2)
                  client.connect(listener.getsockname())
                  server, _ = listener.accept()
                  with server:
                      server.settimeout(2)
                      client.sendall(payload)
                      received = receive_exact(server, len(payload))
                      if received != payload:
                          fail("loopback request payload mismatch")
                      server.sendall(received)
                      if receive_exact(client, len(payload)) != payload:
                          fail("loopback response payload mismatch")
          return count + 1


      def run_filesystem_integrity(count):
          directory = TREE / "filesystem"
          payload = f"livepatch-filesystem-{count}\n".encode("ascii")
          expected = hashlib.sha256(payload).hexdigest()
          temporary = directory / "pending"
          current = directory / "current"
          descriptor = os.open(
              temporary, os.O_CREAT | os.O_TRUNC | os.O_WRONLY | os.O_NOFOLLOW, 0o600
          )
          try:
              os.write(descriptor, payload)
              os.fsync(descriptor)
              before = os.fstat(descriptor)
          finally:
              os.close(descriptor)
          os.replace(temporary, current)
          directory_descriptor = os.open(directory, os.O_RDONLY | os.O_DIRECTORY)
          try:
              os.fsync(directory_descriptor)
          finally:
              os.close(directory_descriptor)
          descriptor = os.open(current, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
          with os.fdopen(descriptor, "rb") as current_file:
              after = os.fstat(current_file.fileno())
              if (
                  not stat.S_ISREG(before.st_mode)
                  or not stat.S_ISREG(after.st_mode)
                  or (
                      before.st_dev,
                      before.st_ino,
                      before.st_uid,
                      before.st_gid,
                      stat.S_IMODE(before.st_mode),
                  )
                  != (
                      after.st_dev,
                      after.st_ino,
                      after.st_uid,
                      after.st_gid,
                      stat.S_IMODE(after.st_mode),
                  )
              ):
                  fail("filesystem rename metadata mismatch")
              if hashlib.sha256(current_file.read()).hexdigest() != expected:
                  fail("filesystem checksum mismatch")
          return count + 1


      WORKERS = {
          "cpu": run_cpu,
          "scheduler": run_scheduler,
          "forkExec": run_fork_exec,
          "cgroupMigration": run_cgroup_migration,
          "loopbackNetwork": run_loopback_network,
          "filesystemIntegrity": run_filesystem_integrity,
      }


      def worker(dimension):
          if dimension not in WORKERS:
              fail("unknown worker dimension")
          count = 0
          try:
              while not stopped():
                  count = WORKERS[dimension](count)
                  publish_counter(dimension, count)
          except BaseException as error:
              atomic_write(STATE / f"error.{dimension}", f"{type(error).__name__}: {error}\n")
              return 1
          return 0


      # F7_WORKLOAD_ADMISSION_BEGIN
      def admit_start_paths():
          for path in (STATE, TREE, CGROUP):
              if path.exists() or path.is_symlink():
                  fail(f"refusing pre-existing workload path: {path}")

          for parent in (STATE.parent, TREE.parent, CGROUP.parent):
              if parent.is_symlink() or not parent.is_dir():
                  fail(f"workload parent is unavailable: {parent}")

          controllers = CGROUP.parent / "cgroup.controllers"
          if controllers.is_symlink() or not controllers.is_file():
              fail("cgroup v2 is unavailable")
      # F7_WORKLOAD_ADMISSION_END


      # F7_WORKLOAD_CREATION_BEGIN
      def create_start_paths():
          STATE.mkdir(mode=0o700)
          (STATE / "counters").mkdir(mode=0o700)
          TREE.mkdir(mode=0o700)
          (TREE / "filesystem").mkdir(mode=0o700)
          CGROUP.mkdir(mode=0o755)
          (CGROUP / "a").mkdir(mode=0o755)
          (CGROUP / "b").mkdir(mode=0o755)
      # F7_WORKLOAD_CREATION_END


      def start():
          admit_start_paths()
          create_start_paths()
          atomic_write(
              STATE / "owner.json",
              json.dumps({"schemaVersion": 1, "token": uuid.uuid4().hex}, sort_keys=True) + "\n",
          )

          records = {}
          try:
              for dimension in DIMENSIONS:
                  log = open(STATE / f"{dimension}.log", "ab", buffering=0)
                  try:
                      child = subprocess.Popen(
                          [sys.argv[0], "worker", dimension],
                          stdin=subprocess.DEVNULL,
                          stdout=log,
                          stderr=log,
                          start_new_session=True,
                      )
                  finally:
                      log.close()
                  records[dimension] = {
                      "pid": child.pid,
                      "pgid": os.getpgid(child.pid),
                      "startTime": process_start_time(child.pid),
                  }
                  atomic_write(STATE / "pids.json", json.dumps(records, sort_keys=True) + "\n")

              deadline = time.monotonic() + 15
              while time.monotonic() < deadline:
                  if all(counter_path(dimension).is_file() for dimension in DIMENSIONS):
                      break
                  for dimension, entry in records.items():
                      if process_state(dimension, entry) != "owned":
                          fail(f"worker exited before readiness: {dimension}")
                  time.sleep(0.02)
              else:
                  fail("workers did not become ready")
              snapshot()
          except BaseException as error:
              try:
                  startup_failure(error, records)
              except BaseException as capture_error:
                  diagnostic_error("startup snapshot failed", capture_error)
              try:
                  cleanup(allow_partial=True)
              except BaseException as cleanup_error:
                  diagnostic_error("startup cleanup failed", cleanup_error)
              raise


      def snapshot_values():
          require_owner()
          records = load_pids()
          errors = sorted(STATE.glob("error.*"))
          if errors:
              fail(errors[0].read_text(encoding="utf-8").strip())
          values = {}
          for dimension in DIMENSIONS:
              if process_state(dimension, records[dimension]) != "owned":
                  fail(f"worker is not alive and owned: {dimension}")
              path = counter_path(dimension)
              if path.is_symlink() or not path.is_file():
                  fail(f"counter is missing: {dimension}")
              raw = path.read_text(encoding="ascii").strip()
              if not raw.isdigit() or int(raw) <= 0:
                  fail(f"counter is invalid: {dimension}")
              values[dimension] = int(raw)
          return values


      def snapshot():
          print(json.dumps(snapshot_values(), sort_keys=True, separators=(",", ":")))


      def progress(baseline):
          expected = json.loads(baseline)
          if sorted(expected) != sorted(DIMENSIONS):
              fail("progress baseline dimensions are invalid")
          values = snapshot_values()
          for dimension in DIMENSIONS:
              if not isinstance(expected[dimension], int) or expected[dimension] <= 0:
                  fail(f"progress baseline is invalid: {dimension}")
              if values[dimension] <= expected[dimension]:
                  fail(f"workload did not progress: {dimension}")
          print(json.dumps(values, sort_keys=True, separators=(",", ":")))


      def cleanup(allow_partial=False):
          if not STATE.exists() and allow_partial:
              return
          require_owner()
          records_path = STATE / "pids.json"
          records = json.loads(records_path.read_text(encoding="utf-8")) if records_path.is_file() else {}
          if not allow_partial and sorted(records) != sorted(DIMENSIONS):
              fail("worker identity set is incomplete")

          (STATE / "stop").touch(mode=0o600, exist_ok=True)
          # Unresolved/exited workers only wait; removal still requires all gone.
          deadline = time.monotonic() + 20
          while time.monotonic() < deadline:
              states = {
                  dimension: process_state(dimension, entry)
                  for dimension, entry in records.items()
              }
              if any(value == "foreign" for value in states.values()):
                  fail("worker identity changed during cleanup")
              if all(value == "gone" for value in states.values()):
                  break
              time.sleep(0.05)
          else:
              for dimension, entry in records.items():
                  state = process_state(dimension, entry)
                  if state == "foreign":
                      fail(f"refusing foreign process during cleanup: {dimension}")
                  if state == "owned":
                      os.killpg(entry["pgid"], signal.SIGTERM)
              deadline = time.monotonic() + 5
              while time.monotonic() < deadline:
                  states = {
                      dimension: process_state(dimension, entry)
                      for dimension, entry in records.items()
                  }
                  if any(value == "foreign" for value in states.values()):
                      fail("worker identity changed after termination")
                  if all(value == "gone" for value in states.values()):
                      break
                  time.sleep(0.05)
              else:
                  fail("owned workers did not terminate")

          for child in (CGROUP / "a", CGROUP / "b"):
              if child.exists():
                  child.rmdir()
          if CGROUP.exists():
              CGROUP.rmdir()
          if TREE.exists():
              shutil.rmtree(TREE)
          shutil.rmtree(STATE)
          if any(path.exists() or path.is_symlink() for path in (STATE, TREE, CGROUP)):
              fail("owned workload paths remain after cleanup")
          print('{"cleanupComplete":true}')


      def main():
          if len(sys.argv) < 2:
              fail("command is required")
          command = sys.argv[1]
          if command == "worker" and len(sys.argv) == 3:
              return worker(sys.argv[2])
          if command == "start" and len(sys.argv) == 2:
              start()
              return 0
          if command == "snapshot" and len(sys.argv) == 2:
              snapshot()
              return 0
          if command == "progress" and len(sys.argv) == 3:
              progress(sys.argv[2])
              return 0
          if command == "cleanup" and len(sys.argv) == 2:
              cleanup()
              return 0
          fail("unsupported command")


      def entrypoint():
          try:
              return main()
          except Exception as error:
              print(f"livepatch-generic-workload: {error}", file=sys.stderr)
              return 1


      if __name__ == "__main__":
          sys.exit(entrypoint())
    '';
  };
in
{
  modules = [
    {
      environment.systemPackages = [
        workload
        pkgs.util-linux
      ];
    }
  ];
}
