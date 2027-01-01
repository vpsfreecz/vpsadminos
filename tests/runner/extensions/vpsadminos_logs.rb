require 'fileutils'
require 'shellwords'

module VpsadminosFailureLogs
  module_function

  def collect(machine, path, test: nil)
    FileUtils.mkdir_p(File.dirname(path))

    # A timed-out guest command can still occupy its worker shell. Reuse the
    # existing reserved channel when the test provides one; ordinary machines
    # without it retain their current command path and collection timeout.
    shell = machine.shells.include?(:diagnostics) ? :diagnostics : nil
    script = diagnostics_script(livepatch: shell == :diagnostics && late_livepatch_test?(test))
    status, output = machine.execute(script, timeout: 300, shell:)

    File.open(path, 'w') do |f|
      f.puts("machine: #{machine.name}")
      f.puts("status: #{status}")
      f.puts
      f.write(output)
    end
  rescue StandardError => e
    File.open(path, 'w') do |f|
      f.puts("machine: #{machine.name}")
      f.puts("diagnostic collection failed: #{e.class}: #{e.message}")
      f.puts(e.backtrace.join("\n")) if e.backtrace
    end
  end

  # This is deliberately separate from the broad post-failure collector.
  def livepatch_snapshot(machine, identity, operation, python:, deadline:, dmesg_start: nil, nmi_backtrace: false)
    raise 'reserved diagnostics shell is missing' unless machine.shells.include?(:diagnostics)

    command = livepatch_snapshot_script(identity, operation, python:, dmesg_start:, nmi_backtrace:)
    now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    return { status: 'late/missed', partial: true } if now >= deadline - 10

    timeout = [15, deadline - now].min
    status, output = machine.execute(command, timeout:, deadline:, shell: :diagnostics)
    bounded = output.byteslice(0, 256 * 1024).dup.force_encoding(Encoding::UTF_8)
    bounded = bounded.scrub.byteslice(0, 256 * 1024).scrub('')
    { status: status, output: bounded,
      truncated: output.bytesize > 256 * 1024 || output.include?('outputTruncated=True'),
      partial: status != 0 || output.include?('partial=True') }
  end

  def livepatch_snapshot_script(identity, operation, python:, dmesg_start: nil, nmi_backtrace: false)
    name = identity.fetch('moduleName')
    raise 'invalid selected module name' unless /\A[a-zA-Z0-9_]+\z/.match?(name)
    raise 'invalid mutation operation' unless %w[insmod disable rmmod].include?(operation)
    raise 'diagnostic Python must be absolute' unless python.start_with?('/')
    # The one-based tail start must fit a signed 64-bit line count.
    unless dmesg_start.nil? || (dmesg_start.is_a?(Integer) && dmesg_start.between?(0, (2**63) - 2))
      raise ArgumentError, 'invalid dmesg start line count'
    end

    argv = [python, '-', name, identity.fetch('module'), operation]
    argv << dmesg_start.to_s unless dmesg_start.nil?
    argv << 'nmi' if nmi_backtrace
    argv = argv.map { |arg| Shellwords.escape(arg) }.join(' ')
    "timeout -k 1 8 #{argv} <<'LIVEPATCH_SNAPSHOT'\n#{livepatch_snapshot_python}LIVEPATCH_SNAPSHOT\n"
  end

  def livepatch_snapshot_python
    <<~'PYTHON'
      import json
      import os
      import signal
      import stat
      import subprocess
      import sys
      import time

      module, module_path, operation = sys.argv[1:4]
      optional = sys.argv[4:]
      dmesg_start = int(optional.pop(0)) if optional and optional[0] != 'nmi' else None
      nmi_requested = optional == ['nmi'] and operation == 'insmod'
      nmi_started = time.monotonic()
      nmi_attempted = False
      dmesg_collected = False
      tool_output_complete = False
      dimensions = ('cpu', 'scheduler', 'forkExec', 'cgroupMigration',
                    'loopbackNetwork', 'filesystemIntegrity')
      reads = 0
      written = 0
      group_written = None
      truncated = False
      partial = False


      def emit(label, value):
          global written, group_written, truncated
          data = (label + ': ' + str(value) + '\n').encode('utf-8', 'backslashreplace')
          capacity = 256 * 1024 - 512 - written
          if group_written is not None:
              capacity = min(capacity, 8192 - 128 - group_written)
          if len(data) > capacity:
              data = data[:max(0, capacity)]
              truncated = True
          sys.stdout.buffer.write(data)
          written += len(data)
          if group_written is not None:
              group_written += len(data)


      def read_file(path, limit, directory=None):
          global reads, partial
          if reads >= 128:
              partial = True
              emit(path, 'missing: file-read cap exhausted')
              return None
          reads += 1
          try:
              fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=directory)
              try:
                  if directory is not None and not stat.S_ISREG(os.fstat(fd).st_mode):
                      raise ValueError('not a regular workload file')
                  value = os.read(fd, limit)
              finally:
                  os.close(fd)
              if len(value) >= limit:
                  partial = True
                  emit(path, 'possibly truncated')
              return value[:limit]
          except (OSError, ValueError) as error:
              partial = True
              emit(path, 'missing/raced: ' + str(error))
              return None


      def show_file(path, limit, directory=None):
          value = read_file(path, limit, directory)
          emit(path, repr(value))
          return value


      def process_identity(raw):
          if raw is None:
              return None
          try:
              prefix, fields = raw.rsplit(b')', 1)
              fields = fields.split()
              return dict(pid=int(prefix.split(b'(', 1)[0]), state=fields[0].decode(),
                          pgid=int(fields[2]), startTime=int(fields[19]))
          except (ValueError, IndexError, UnicodeError):
              return None


      def tool_tail(command, maximum, tail=False):
          global tool_output_complete
          result = subprocess.run(['sh', '-c', command + (' | tail -c ' if tail else ' | head -c ') + str(maximum)],
                                  stdout=subprocess.PIPE, stderr=subprocess.STDOUT, check=False)
          tool_output_complete = result.returncode == 0 and len(result.stdout) < maximum
          emit('bounded tool pipeline status', result.returncode)
          if len(result.stdout) >= maximum:
              emit('bounded tool output', 'possibly truncated')
          return result.stdout[:maximum]


      def matches_mutation(argv):
          if not argv:
              return False
          executable = os.path.basename(argv[0])
          if operation == 'insmod':
              return (executable == b'insmod' and argv[1:] == [module_path.encode()]) or (
                  executable == b'kmod' and argv[1:] == [b'insmod', module_path.encode()])
          if operation == 'rmmod':
              return (executable == b'rmmod' and argv[1:] == [module.encode()]) or (
                  executable == b'kmod' and argv[1:] == [b'rmmod', module.encode()])
          return executable == b'sh' and argv[1:] == [b'-c', ('echo 0 > /sys/kernel/livepatch/' + module + '/enabled').encode()]


      class TaskTimeout(Exception):
          pass


      def task_alarm(_signum, _frame):
          raise TaskTimeout('task group exceeded one second')


      def collect_task(pid, tid, reason, recorded=None):
          global group_written, partial
          group_written = 0
          observation = None
          previous_handler = signal.signal(signal.SIGALRM, task_alarm)
          try:
              signal.setitimer(signal.ITIMER_REAL, 1)
              emit('task group', dict(pid=pid, tid=tid, reason=reason, recorded=recorded))
              before = show_file('/proc/%s/stat' % pid, 1024)
              command = show_file('/proc/%s/cmdline' % pid, 2048)
              stack = None
              for field, limit in [('wchan', 512), ('stack', 3072), ('patch_state', 128)]:
                  value = show_file('/proc/%s/task/%s/%s' % (pid, tid, field), limit)
                  if field == 'stack':
                      stack = value
              after = show_file('/proc/%s/stat' % pid, 1024)
              first, last = process_identity(before), process_identity(after)
              state = 'observed'
              if first is None or last is None:
                  state = 'missing/exited/malformed'
              elif first['startTime'] != last['startTime'] or first['pgid'] != last['pgid']:
                  state = 'raced/reused'
              elif last['state'] in ('Z', 'X', 'x'):
                  state = 'exited'
              elif recorded is not None:
                  same = all(first[key] == last[key] == recorded[key] for key in ('pid', 'pgid', 'startTime'))
                  state = 'recorded identity matches' if same else 'reused/identity mismatch'
                  if not command or not all(token in command.split(b'\0') for token in (b'worker', reason.encode())):
                      state += '; worker argv missing/mismatch'
              emit('identity observation only, no ownership grant', dict(before=first, after=last, state=state))
              if first and last and first['pid'] == last['pid'] == pid and all(
                      first[key] == last[key] for key in ('pgid', 'startTime')):
                  observation = dict(identity=last, before=first, argv=command, stack=stack)
          except TaskTimeout as error:
              partial = True
              emit('task group partial', str(error))
          finally:
              signal.setitimer(signal.ITIMER_REAL, 0)
              signal.signal(signal.SIGALRM, previous_handler)
              group_written = None
              # The reserved128 bytes keep this footer inside the8KiB bound.
              emit('end task group', pid)
          return observation


      def loader_matches(observation):
          if observation is None or observation['stack'] != b'':
              return False
          if observation['identity']['state'] != 'R' or observation['before']['state'] != 'R':
              return False
          command = observation['argv']
          return (command is not None and len(command) < 2048 and command.endswith(b'\0') and
                  matches_mutation(command.rstrip(b'\0').split(b'\0')))


      def nmi_backtrace(observation):
          global nmi_attempted, partial
          # The task's one-second alarm has already been disarmed. NMI polling
          # is guest kernel work; userspace timeout cannot promise to cancel it.
          if nmi_attempted:
              return
          nmi_attempted = True
          if not candidate_scan_complete:
              emit('NMI backtrace skipped', 'candidate scan incomplete: table or cmdline/read budget uncertainty')
              return
          if len(mutation_tasks) != 1 or not loader_matches(observation):
              emit('NMI backtrace skipped', 'ambiguous, non-running, raced or nonempty/missing stack')
              return
          identity = observation['identity']
          pid = identity['pid']
          online = read_file('/sys/devices/system/cpu/online', 256)
          try:
              if online is None or len(online) >= 256:
                  raise ValueError('missing/truncated online CPU set')
              cpus = set()
              for item in online.decode('ascii').strip().split(','):
                  parts = item.split('-')
                  if len(parts) not in (1, 2) or not all(part.isdigit() for part in parts):
                      raise ValueError('invalid online CPU set')
                  low, high = int(parts[0]), int(parts[-1])
                  if high < low or high - low >= 8:
                      raise ValueError('online CPU set exceeds eight')
                  cpus.update(range(low, high + 1))
              if not cpus or len(cpus) > 8:
                  raise ValueError('online CPU set exceeds eight')
          except (ValueError, UnicodeError) as error:
              emit('NMI backtrace skipped', str(error))
              return
          before = process_identity(read_file('/proc/%s/stat' % pid, 1024))
          command = read_file('/proc/%s/cmdline' % pid, 2048)
          if (before != identity or command != observation['argv'] or
                  time.monotonic() - nmi_started >= 7):
              emit('NMI backtrace skipped', dict(reason='late/exited/reused/argv race', identity=before))
              return
          record = dict(loader=identity, onlineCpus=sorted(cpus), monotonic=time.monotonic(),
                        uptime=repr(read_file('/proc/uptime', 256)),
                        frames='partial/coalesced/missing CPU or task frames possible; RIP is instantaneous')
          emit('NMI backtrace request', record)
          sys.stdout.buffer.flush()
          fd = None
          try:
              fd = os.open('/proc/sysrq-trigger', os.O_WRONLY | os.O_NOFOLLOW | os.O_CLOEXEC)
              count = os.write(fd, b'l')
              emit('NMI backtrace write', dict(bytes=count, monotonic=time.monotonic(),
                                             completeCpuDump=False, insertionSuccess=False))
              if count != 1:
                  partial = True
          except OSError as error:
              partial = True
              emit('NMI backtrace write error', str(error))
          finally:
              if fd is not None:
                  os.close(fd)
          after = process_identity(read_file('/proc/%s/stat' % pid, 1024))
          emit('NMI backtrace post-request', dict(identity=after, sameIdentity=after == identity,
                                                uptime=repr(read_file('/proc/uptime', 256)),
                                                monotonic=time.monotonic()))
          partial = True  # A write return cannot establish complete NMI delivery.


      def collect_dmesg():
          global dmesg_collected
          if not dmesg_collected:
              # Match the qualification interval before applying the byte cap.
              # Only stdout is line-filtered; diagnostic stderr remains visible.
              command = 'dmesg 2>&1' if dmesg_start is None else (
                  '{ dmesg | tail -n +%d; } 2>&1' % (dmesg_start + 1))
              emit('dmesg tail', tool_tail(command, 65536, tail=True).decode('utf-8', 'backslashreplace'))
              dmesg_collected = True
              if nmi_attempted:
                  emit('NMI backtrace frame coverage', 'unverified: coalesced, missing or truncated frames possible')


      # MUTATION_SNAPSHOT_MAIN_BEGIN -- fake fixtures execute these same helpers.
      for prefix, fields in [('/sys/kernel/livepatch/', ('enabled', 'transition', 'replace')),
                             ('/sys/module/', ('initstate', 'refcnt', 'taint'))]:
          for field in fields:
              show_file(prefix + module + '/' + field, 512)
      for path in ('/proc/uptime', '/proc/loadavg', '/proc/pressure/cpu', '/proc/pressure/io', '/proc/pressure/memory'):
          show_file(path, 4096)

      def collect_workload():
          global partial
          records = {}
          state_dir = counters_dir = None
          try:
              state_dir = os.open('/run/livepatch-generic-workload', os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
              owner = show_file('owner.json', 4096, state_dir)
              raw_records = show_file('pids.json', 4096, state_dir)
              try:
                  if raw_records is None or len(raw_records) >= 4096:
                      raise ValueError('missing or truncated worker identity set')
                  records = json.loads(raw_records)
                  if not isinstance(records, dict) or set(records) != set(dimensions):
                      raise ValueError('incomplete worker identity set')
                  for entry in records.values():
                      if not isinstance(entry, dict) or set(entry) != {'pid', 'pgid', 'startTime'} or not all(
                              type(entry[key]) is int and entry[key] > 0 for key in entry):
                          raise ValueError('malformed worker identity')
              except (ValueError, TypeError) as error:
                  partial = True
                  emit('pids.json', 'ambiguous/malformed: ' + str(error))
                  records = {}
              try:
                  counters_dir = os.open('counters', os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW, dir_fd=state_dir)
              except OSError as error:
                  emit('counters', 'missing/no-follow: ' + str(error))
              for dimension in dimensions:
                  if counters_dir is not None:
                      show_file(dimension, 4096, counters_dir)
                  show_file('error.' + dimension, 4096, state_dir)
          except OSError as error:
              partial = True
              emit('workload directory', 'missing/no-follow: ' + str(error))
          finally:
              for directory in (counters_dir, state_dir):
                  if directory is not None:
                      os.close(directory)
          return records

      records = {} if nmi_requested else collect_workload()

      table = tool_tail('ps -eLo pid=,tid=,ppid=,pgid=,state=,wchan:32=,comm= 2>&1', 32768)
      candidate_scan_complete = tool_output_complete and table.endswith(b'\n')
      emit('pid tid parent group state wchan comm table', table.decode('utf-8', 'backslashreplace'))
      rows = []
      for line in table.splitlines():
          fields = line.split()
          if len(fields) == 7 and all(field.isdigit() for field in fields[:4]):
              rows.append((int(fields[0]), int(fields[1]), fields[4], fields[6]))
      emit('task table partial/malformed', not rows or len(rows) != len(table.splitlines()))
      candidate_scan_complete = candidate_scan_complete and bool(rows) and len(rows) == len(table.splitlines())
      mutation_tasks = []
      scanned = set()
      for pid, tid, state, comm in rows:
          if pid in scanned or comm not in (b'insmod', b'modprobe', b'rmmod', b'kmod', b'sh'):
              continue
          if reads >= 128 - 8 * 6:
              candidate_scan_complete = False
              emit('mutation candidates', 'ambiguous: cmdline-read budget exhausted')
              break
          scanned.add(pid)
          argv = read_file('/proc/%s/cmdline' % pid, 2048)
          if argv is None or len(argv) >= 2048 or not argv.endswith(b'\0'):
              candidate_scan_complete = False
              continue
          if matches_mutation(argv.rstrip(b'\0').split(b'\0')):
              mutation_tasks.append((pid, tid, 'exact mutation argv', None))
      emit('exact mutation candidates (observation, not ownership)', dict(
          count=len(mutation_tasks), ambiguous=not candidate_scan_complete or len(mutation_tasks) != 1))
      precollected = set()
      if nmi_requested:
          observation = None
          if len(mutation_tasks) == 1:
              pid, tid, reason, entry = mutation_tasks[0]
              observation = collect_task(pid, tid, reason, entry)
              precollected.add(pid)
          nmi_backtrace(observation)
          collect_dmesg()
          records = collect_workload()
      selected = mutation_tasks + [(entry['pid'], entry['pid'], dimension, entry) for dimension, entry in records.items()]
      # Preserve the existing loader-first, then D-state selector, deduplicating groups.
      selected += [(pid, tid, 'loader/D-state selector', None) for pid, tid, state, comm in rows
                   if comm in (b'insmod', b'modprobe')]
      selected += [(pid, tid, 'loader/D-state selector', None) for pid, tid, state, comm in rows if state.startswith(b'D')]
      by_pid = {}
      for dimension, entry in records.items():
          by_pid.setdefault(entry['pid'], []).append((dimension, entry))
      seen = precollected.copy()
      for pid, tid, reason, entry in selected:
          if pid in seen:
              emit('duplicate task group', pid)
              continue
          if len(seen) == 8:
              emit('task groups', 'truncated: eight-group cap')
              break
          seen.add(pid)
          if entry is None and pid in by_pid:
              dimension, entry = by_pid[pid][0]
              emit('recorded PID also selected by ' + reason, by_pid[pid])
              reason = dimension
          if len(by_pid.get(pid, [])) > 1:
              emit('ambiguous duplicate recorded PID', by_pid[pid])
          collect_task(pid, tid, reason, entry)
      collect_dmesg()
      footer = '\npartial=%s fileReads=%d/128 taskGroups=%d/8 outputTruncated=%s\n' % (
          partial or reads >= 128 or truncated, reads, len(seen), truncated)
      sys.stdout.buffer.write(footer.encode())
    PYTHON
  end

  # TestList retains the suffixed path and templateArgs from the real row.
  # Never infer qualification from a name substring or use an ordinary shell.
  def late_livepatch_test?(test)
    return false unless test && test.template_args.is_a?(Hash)

    row = test.template_args['row']
    row.is_a?(Hash) && row['rowId'].is_a?(String) && !row['rowId'].empty? &&
      test.path == "kernel/livepatch-set@#{row['rowId']}" &&
      row['template'] == 'kernel/livepatch-set' && row['scope'] == 'set' &&
      row['validator'] == 'builtin/generic-livepatch-safety-v1' &&
      %w[busy-transition aged-transition].include?(row['role']) && !row['managerFixture']
  end

  def late_livepatch_script(phase)
    # Ruby is already in the guest defaults. Bound stderr too, including a
    # missing interpreter. A pipeline status alone is not a successful sample:
    # a missing summary, any cap, timeout or race leaves the evidence unknown.
    <<~SH
      printf '\n===== post-failure livepatch #{phase} (not at expiry) =====\n'
      timeout -k 1 2 sh -c 'ruby - "$1" 2>&1 | head -c 31744' late-livepatch #{phase} <<'LATE_LIVEPATCH'
      #{late_livepatch_ruby}LATE_LIVEPATCH
      printf 'post-failure #{phase} pipeline status=%s; missing summary/caps/timeouts mean unknown\n' "$?"
    SH
  end

  def late_livepatch_ruby
    <<~'RUBY'
      require 'json'
      $stdout.sync = true
      remaining = 30_000
      emit = lambda do |label, value|
        line = JSON.generate([label, value]) + "\n"
        if line.bytesize <= remaining
          print line
          remaining -= line.bytesize
        else
          puts '["unknown","output cap"]' if remaining >= 32
          remaining = 0
        end
      end
      read = lambda do |path, limit = 2048|
        data = File.open(path, File::RDONLY | File::NOFOLLOW | File::NONBLOCK) { |f| f.read(limit) }.to_s
        emit.call('unknown', "read cap: #{path}") if data.bytesize >= limit
        data.bytesize < limit ? data : nil
      rescue StandardError => e
        emit.call('unknown', "#{path}: #{e.class}")
        nil
      end
      identity = lambda do |pid|
        raw = read.call("/proc/#{pid}/stat")
        next nil unless raw

        fields = raw.rpartition(')').last.split
        next nil unless raw.start_with?("#{pid} (") && fields.length >= 20
        next nil unless /\A[A-Za-z]\z/.match?(fields[0]) &&
                        [1, 2, 11, 12, 19].all? { |i| /\A[0-9]+\z/.match?(fields[i]) }

        { pid: pid, state: fields[0], parent: fields[1], group: fields[2],
          userTicks: fields[11], systemTicks: fields[12], startTicks: fields[19] }
      end
      begin
        emit.call('post-failure phase', ARGV.fetch(0))
        emit.call('uptime before', read.call('/proc/uptime'))
        emit.call('release', read.call('/proc/sys/kernel/osrelease'))
        if ARGV[0] == 'entry'
          # Filter by comm BEFORE the cap: unrelated low-PID tasks cannot hide
          # a late writer. ps failure/overflow never establishes writer absence.
          table = IO.popen(['ps', '-C', 'sh', '-o', 'pid='], err: File::NULL) { |f| f.read(4096) }.to_s
          emit.call('candidate table status', $?&.exitstatus)
          pids = table.lines.map(&:strip)
          emit.call('candidate scan', 'unknown if raced; capped at 64 shell candidates')
          emit.call('unknown', 'candidate cap') if table.bytesize >= 4096 || pids.length > 64
          count = 0
          pids.take(64).each do |pid|
            next unless /\A[1-9][0-9]*\z/.match?(pid)

            before = identity.call(pid)
            argv = read.call("/proc/#{pid}/cmdline")
            next unless argv&.end_with?("\0")

            args = argv.split("\0")
            next unless args.length == 3 && File.basename(args[0]) == 'sh' && args[1] == '-c'

            match = /\Aecho 0 > \/sys\/kernel\/livepatch\/([a-zA-Z0-9_]+)\/enabled\z/.match(args[2])
            next unless match

            count += 1
            if count > 8
              emit.call('unknown', 'writer group cap (8)')
              break
            end
            emit.call('disable writer', { module: match[1], before: before })
            %w[status patch_state wchan stack].each do |name|
              data = read.call("/proc/#{pid}/#{name}")
              data = data&.lines&.grep(/\A(?:State|PPid|NSpgid|SigPnd|ShdPnd|SigBlk):/)&.join if name == 'status'
              emit.call(name, data)
            end
            after = identity.call(pid)
            same = before && after && %i[pid group startTicks].all? { |key| before[key] == after[key] }
            emit.call('writer after', { identity: after, sameIdentity: !!same })
            emit.call('unknown', 'writer raced/reused/missing') unless same
          end
          emit.call('writer matches', { sampled: [count, 8].min, ambiguous: count != 1,
                                       absence: 'not proved by a bounded racing scan' })
        end
        # Sysfs/module presence is sampled, not an assertion of final teardown.
        names = []
        ['/sys/kernel/livepatch', '/sys/module'].each do |directory|
          Dir.foreach(directory) do |name|
            next unless /\A[a-zA-Z0-9_]+\z/.match?(name)
            next if directory == '/sys/module' && !name.start_with?('lp_')
            next if names.include?(name)

            if names.length == 16
              emit.call('unknown', 'livepatch/module directory cap (16)')
              break
            end
            names << name
          end
        end
        names.each do |name|
          flags = %w[enabled transition replace].to_h { |flag| [flag, read.call("/sys/kernel/livepatch/#{name}/#{flag}")] }
          flags['livepatchPresent'] = File.directory?("/sys/kernel/livepatch/#{name}")
          flags['modulePresent'] = File.directory?("/sys/module/#{name}")
          emit.call('livepatch', { module: name, flags: flags })
        end
        emit.call('livepatch/module names', names)
        # Default dmesg has raw kernel timestamps. Keep only a fixed-size tail,
        # never evaluate observed text, and do not infer duration from syslog.
        log = IO.popen('dmesg 2>&1 | tail -c 8192') { |f| f.read(8192) }.to_s
        emit.call('kernel transition tail (raw; completeness unknown)', log.lines.grep(/livepatch:/).join)
        emit.call('uptime after', read.call('/proc/uptime'))
        emit.call('summary', 'post-failure only; missing/raced/capped evidence is unknown')
      rescue StandardError => e
        emit.call('unknown', "sample incomplete: #{e.class}")
      end
    RUBY
  end

  def diagnostics_script(livepatch: false)
    broad = broad_diagnostics_script
    return broad unless livepatch

    "set +e\n#{late_livepatch_script('entry')}#{broad}\n" \
      "broad_status=$?\n#{late_livepatch_script('end')}exit \"$broad_status\"\n"
  end

  def broad_diagnostics_script
    <<~'SH'
      set +e

      section() {
        printf '\n===== %s =====\n' "$*"
      }

      run() {
        section "$*"
        "$@" 2>&1
      }

      run_sh() {
        section "$1"
        sh -c "$1" 2>&1
      }

      show_file() {
        file="$1"
        [ -e "$file" ] || return 0
        section "$file"
        cat "$file" 2>&1
      }

      show_glob() {
        pattern="$1"

        for file in $pattern; do
          [ -e "$file" ] || continue
          show_file "$file"
        done
      }

      run date -Ins
      run uname -a
      run uptime
      run free -m
      run df -h
      show_glob '/proc/pressure/*'
      # A routed guest can remain running while its host route is unusable.
      # Snapshot route selection and link state before teardown removes the veth.
      run_sh 'timeout 10 ip -o link show'
      run_sh 'timeout 10 ip -4 addr show'
      run_sh 'timeout 10 ip -4 rule show'
      run_sh 'timeout 10 ip -4 route show table all'
      run dmesg -T
      run ps -eo pid,ppid,stat,comm,args
      run ps -eLo pid,tid,stat,wchan:32,comm

      # A timed-out module loader can remain running rather than blocked.
      # Prioritize it without letting other blocked threads exhaust the cap.
      section 'module loader and blocked task kernel stacks (at most 32 threads)'
      ps -eLo pid=,tid=,stat=,comm= |
        awk '
          $4 ~ /^(insmod|modprobe)$/ {
            if (loader_count < 32) loaders[++loader_count] = $1 " " $2
            next
          }
          $3 ~ /^D/ && blocked_count < 32 { blocked[++blocked_count] = $1 " " $2 }
          END {
            for (i = 1; i <= loader_count; i++) print loaders[i]
            for (i = 1; i <= blocked_count; i++) print blocked[i]
          }
        ' |
        head -n 32 |
        while read -r pid tid; do
          run timeout 2 cat "/proc/$pid/task/$tid/wchan" "/proc/$pid/task/$tid/stack"
        done


      # A ps snapshot shows blocked tasks but not what they await. Capture
      # a bounded set of kernel stacks before teardown changes their state.
      section 'D-state and ZFS sync-task kernel stacks'
      ps -eo pid=,stat=,comm= |
        awk '$2 ~ /^D/ || $3 == "dp_sync_taskq" { print $1, $2, $3 }' |
        head -n 16 |
        while read -r pid state comm; do
          section "/proc/$pid/stack ($state $comm)"
          timeout 2 cat "/proc/$pid/stack" 2>&1
        done

      run_sh 'sv status /service/*'

      if command -v osctl >/dev/null 2>&1; then
        # RPC clients can block in a Ruby pipe read without entering D-state.
        # Snapshot them before diagnostic container queries create new workers.
        section 'osctld Ruby thread backtraces'
        timeout 10 osctl debug threads ls 2>&1
        printf 'osctl debug threads ls status=%s\n' "$?"

        run_sh 'timeout 10 osctl pool ls'
        run_sh 'timeout 10 osctl ct ls'
        run_sh 'timeout 10 osctl ct ls -H -o pool,id,state,init_pid 2>/dev/null || true'

        # DNS readiness failures need the guest's state, not only host routes.
        # Avoid the attach helper under investigation; never change networking.
        section 'Running guest resolver/address/route state'
        {
          timeout 10 osctl ct ls -H -o pool,id,state,init_pid
          printf 'guest PID listing status=%s\n' "$?" >&2
        } |
          awk '$3 == "running" && $4 ~ /^[1-9][0-9]*$/ { print $1, $2, $4 }' |
          head -n 16 |
          while read -r pool id pid; do
            section "$pool:$id network (init $pid)"
            timeout 5 nsenter -t "$pid" -n -- sh -c \
              'ip -o link show; ip -4 addr show; ip -6 addr show; ip -4 route show table all; ip -6 route show table all' 2>&1
            section "$pool:$id guest resolver/network/package identity (init $pid)"
            # Resolve absolute symlinks inside the guest root as well.
            timeout 2 nsenter -t "$pid" -m -r -- /bin/sh -c \
              'PATH=/run/current-system/sw/bin:/usr/sbin:/usr/bin:/sbin:/bin
               for file in /etc/os-release /etc/resolv.conf /etc/nsswitch.conf /etc/network/interfaces /etc/network/interfaces.d/*; do
                 [ -r "$file" ] || continue
                 printf "\n--- %s ---\n" "$file"
                 cat "$file"
               done
               printf "\n--- DHCP client executables ---\n"
               for client in dhcpcd dhclient udhcpc; do command -v "$client"; done
               if command -v dpkg-query >/dev/null 2>&1; then
                 printf "\n--- DHCP/network/resolver package status ---\n"
                 dpkg-query -s ifupdown dhcpcd-base isc-dhcp-client udhcpc systemd-resolved
               fi' 2>&1
            printf 'guest resolver/network/package snapshot status=%s\n' "$?"
            # Correct DHCP configuration and an installed client do not explain
            # a missing lease. Keep the service's original startup error too.
            # Do not filter by boot ID: an invalidated proc bind can change it.
            section "$pool:$id guest networking journal (init $pid)"
            timeout -k 1 5 nsenter -t "$pid" -m -r -- /bin/sh -c \
              'PATH=/run/current-system/sw/bin:/usr/sbin:/usr/bin:/sbin:/bin
               if command -v journalctl >/dev/null 2>&1; then
                 journalctl --no-pager -n 80 -o short-iso-precise \
                   -u networking.service -u systemd-networkd.service \
                   -u NetworkManager.service -u "dhcpcd*" -u "ifup*"
               else
                 printf "guest journalctl is unavailable\n"
               fi' 2>&1
            printf 'guest networking journal snapshot status=%s\n' "$?"
          done
      fi

      run_sh 'ls -la /run/osctl /run/osctl/pools /service/osctld /var/log /tank/log /tank/log/ct 2>/dev/null'

      show_file /var/log/osctld
      show_file /var/log/messages
      show_glob '/tank/log/ct/*'
      show_glob '/tank/log/ct/*.destroyed'
      show_glob '/tmp/osctld-restart-jobs/*'
      show_glob '/tmp/osctld-restart-blocks/*/*'
    SH
  end
end

TestRunner::Hook.subscribe(:after_test_script_run) do |script_result:, machines:, state_dir:, test: nil, **|
  next unless script_result.unexpected_result?

  machines.each_value do |machine|
    next unless machine.running? && machine.can_execute?

    path = File.join(state_dir, "#{machine.name}-failure-diagnostics.log")
    VpsadminosFailureLogs.collect(machine, path, test:)
  end
end
