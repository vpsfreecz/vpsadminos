{
  common,
  nativeAffinity ? null,
  ordinaryKernel ? null,
  includeAboveHost ? true,
}:
let
  nativeAffinityScript = ''
    require 'json'
    require 'shellwords'

    def self.native_affinity(arch, size, container: true, mode: '--sentinel')
      command = "/scripts/affinity-#{arch} #{size} #{mode}"
      command = "osctl ct runscript #{@native_affinity_testct} #{command}" if container
      # Only a successfully executed raw probe reports errno. A missing
      # binary or unsupported IA32 ABI must fail setup, not count as EINVAL.
      data = JSON.parse(stable.succeeds(command)[1])
      expect(data.fetch('word_bits')).to eq(arch == '386' ? 32 : 64)
      expect(data.fetch('syscall_number')).to eq(arch == '386' ? 242 : 204)
      expect(data.fetch('requested_bytes')).to eq(size)
      data
    end

    def self.expect_native_affinity_mask(data, size, cpus)
      expect(data.fetch('return_value')).to eq(size)
      expect(data.fetch('errno')).to eq(0)
      expect(data.fetch('cpus')).to eq(cpus)
      bytes = Array.new(size, 0)
      cpus.each { |cpu| bytes[cpu / 8] |= 1 << (cpu % 8) }
      expected = ('a5' * 16) + bytes.pack('C*').unpack1('H*') + ('a5' * 16)
      # Exact zeroes inside the copied extent and unchanged guards on
      # both sides distinguish a full copy from stale or truncated data.
      expect(data.fetch('buffer_hex')).to eq(expected)
    end

    def self.expect_native_affinity_error(data, size, errno)
      expect(data.fetch('return_value')).to eq(-1)
      expect(data.fetch('errno')).to eq(errno)
      expect(data.fetch('cpus')).to eq([])
      expect(data.fetch('buffer_hex')).to eq('a5' * (size + 32))
    end

    describe 'stable native CPU affinity' do
      before(:context) do
        stable.start
        stable.wait_for_osctl_pool('tank')
        stable.wait_until_online

        evidence = JSON.parse(stable.succeeds(
          'cat /run/booted-system/etc/vpsadminos/security-evidence.json'
        )[1])
        expect(evidence.fetch('kernelVersion')).to eq('${nativeAffinity.stable.version}')
        expect(evidence.fetch('kernelSourceRevision')).to eq('${nativeAffinity.stable.rev}')
        expect(stable.succeeds('uname -r')[1].strip).to eq('${nativeAffinity.stable.version}')
        expect(stable.succeeds('uname -m')[1].strip).to eq('x86_64')
        stable.succeeds('test ! -e /etc/livepatch-regression/admission.json')
        stable.succeeds('test -z "$(find /sys/kernel/livepatch -mindepth 1 -maxdepth 1 -type d -print)"')
        { 'possible' => '0-127', 'present' => '0-7', 'online' => '0-7' }.each do |view, expected|
          expect(stable.succeeds(
            "cat /sys/devices/system/cpu/#{view}"
          )[1].strip).to eq(expected)
        end

        stable.mkdir_p('/scripts')
        %w[amd64 386].each do |arch|
          stable.push_file('${nativeAffinity.probes}/bin/affinity-' + arch, '/scripts/affinity-' + arch)
          stable.succeeds("chmod 0755 /scripts/affinity-#{arch}")
        end

        @native_affinity_testct = get_container_id('kcpuv2-native-affinity')
        stable.all_succeed(
          "osctl ct new --distribution alpine #{@native_affinity_testct}",
          "osctl ct unset start-menu #{@native_affinity_testct}",
          "osctl ct netif new bridge --link lxcbr0 #{@native_affinity_testct} eth0",
          "osctl ct set cpu-limit #{@native_affinity_testct} 400",
          "osctl ct start #{@native_affinity_testct}"
        )
        stable.wait_until_container_online(@native_affinity_testct, timeout: 60)
        %w[possible online].each do |view|
          expect(stable.succeeds(
            "osctl ct exec #{@native_affinity_testct} cat /sys/devices/system/cpu/#{view}"
          )[1].strip).to eq('0-3')
        end
      end

      after(:context) do
        stable.succeeds("osctl ct del -f --prune #{@native_affinity_testct}") if @native_affinity_testct
      end

      describe 'native short-buffer affinity on both syscall ABIs' do
        %w[amd64 386].each do |arch|
          it "copies exact virtual masks and zeroes for #{arch}" do
            expect_native_affinity_mask(native_affinity(arch, 16), 16, [0, 1, 2, 3])
            expect_native_affinity_mask(native_affinity(arch, 8), 8, [0, 1, 2, 3])
          end

          it "preserves the ordinary host contract for #{arch}" do
            expect_native_affinity_mask(native_affinity(arch, 16, container: false), 16, (0..7).to_a)
            expect_native_affinity_error(native_affinity(arch, 8, container: false), 8, 22)
          end

          it "rejects zero and misaligned lengths without copying for #{arch}" do
            [true, false].each do |container|
              [0, 1, 7, 17].each do |size|
                expect_native_affinity_error(native_affinity(arch, size, container: container), size, 22)
              end
            end
          end

          it "returns EFAULT through accepted copy paths for #{arch}" do
            [[true, 8], [true, 16], [false, 16]].each do |container, size|
              fault = native_affinity(arch, size, container: container, mode: '--fault')
              expect(fault.fetch('return_value')).to eq(-1)
              expect(fault.fetch('errno')).to eq(14)
              expect(fault.fetch('cpus')).to eq([])
            end
          end
        end

        it 'uses the four-byte IA32 alignment independently of native words' do
          expect_native_affinity_mask(native_affinity('386', 4), 4, [0, 1, 2, 3])
          expect_native_affinity_error(native_affinity('amd64', 4), 4, 22)
          expect_native_affinity_error(native_affinity('386', 4, container: false), 4, 22)
        end

        it 'returns complete CPU records across concurrent stable reads' do
          # Release independent guest readers together, not serial console calls.
          # The second wave crosses a cache interval; it does not prove a miss.
          probe = <<~'SH'
            set -eu
            work=$(mktemp -d)
            trap 'rm -rf "$work"' EXIT
            trap 'exit 1' HUP INT TERM
            for wave in 1 2; do
              gate="$work/go-$wave"
              pids=""
              for reader in 1 2 3 4; do
                (
                  touch "$work/ready-$wave-$reader"
                  while test ! -e "$gate"; do sleep 0.01; done
                  for sample in 1 2; do
                    cat /proc/cpuinfo > "$work/host-$wave-$reader-$sample"
                  done
                ) &
                pids="$pids $!"
              done
              (
                touch "$work/ready-$wave-ct"
                while test ! -e "$gate"; do sleep 0.01; done
                for sample in 1 2; do
                  osctl ct exec "$1" cat /proc/cpuinfo > "$work/ct-$wave-$sample"
                done
              ) &
              pids="$pids $!"
              for reader in 1 2 3 4 ct; do
                while test ! -e "$work/ready-$wave-$reader"; do sleep 0.01; done
              done
              touch "$gate"
              failed=0
              for pid in $pids; do wait "$pid" || failed=1; done
              test "$failed" = 0
              if test "$wave" = 1; then sleep 6; fi
            done
            for snapshot in "$work"/host-* "$work"/ct-*; do
              printf '%s\t' "$(basename "$snapshot")"
              base64 -w0 "$snapshot"
              printf '\n'
            done
          SH
          _, output = stable.succeeds(
            "timeout --kill-after=5 55 bash -c #{Shellwords.escape(probe)} -- " \
              "#{Shellwords.escape(@native_affinity_testct)}",
            timeout: 65
          )
          snapshots = output.lines(chomp: true).map { |line| line.split("\t", 2) }
          expected_names = [1, 2].flat_map do |wave|
            [1, 2, 3, 4].product([1, 2]).map do |reader, sample|
              "host-#{wave}-#{reader}-#{sample}"
            end + [1, 2].map { |sample| "ct-#{wave}-#{sample}" }
          end
          expect(snapshots.map(&:first).sort).to eq(expected_names.sort)
          snapshots.each do |name, encoded|
            raw = encoded.unpack1('m0')
            expect(raw).not_to include("\0"), name
            expect(raw).to end_with("\n\n"), name
            records = raw.split("\n\n", -1)
            expect(records.pop).to eq(""), name
            cpus = name.start_with?('host-') ? (0..7).to_a : (0..3).to_a
            expect(records.length).to eq(cpus.length), name
            ids = records.flat_map { |record| record.scan(/^processor[ \t]*:[ \t]*(\d+)$/).flatten }
            expect(ids).to eq(cpus.map(&:to_s)), name
            records.each_with_index do |record, cpu|
              lines = record.lines(chomp: true)
              expect(record.scan(/^processor[ \t]*:/).length).to eq(1), name
              expect(lines.first).to match(/\Aprocessor[ \t]*:[ \t]*#{cpu}\z/), name
              ['vendor_id', 'model name', 'flags'].each do |field|
                matches = lines.grep(/\A#{Regexp.escape(field)}[ \t]*:/)
                expect(matches.length).to eq(1), "#{name}: #{field}"
                expect(matches.first).to match(/:[ \t]*\S/), "#{name}: #{field}"
              end
              expect(lines.last).to match(/\Apower management:[^\n]*\z/), name
            end
          end
        end

        it 'rejects a virtual mask whose highest bit exceeds the short buffer' do
          begin
            # The quota-derived view can exceed active CPUs. Avoid taskset
            # or setaffinity here: inherited stored fake affinity would test
            # a different path. Establish the real wide view before rejection.
            stable.succeeds("osctl ct set cpu-limit #{@native_affinity_testct} 6500")
            %w[possible online].each do |view|
              expect(stable.succeeds(
                "osctl ct exec #{@native_affinity_testct} cat /sys/devices/system/cpu/#{view}"
              )[1].strip).to eq('0-64')
            end
            %w[amd64 386].each do |arch|
              expect_native_affinity_mask(native_affinity(arch, 16), 16, (0..64).to_a)
              expect_native_affinity_error(native_affinity(arch, 8), 8, 22)
            end
          ensure
            stable.succeeds("osctl ct set cpu-limit #{@native_affinity_testct} 400")
          end
        end
      end
    end
  '';

  mkCpuViewScript =
    cgroupsVersion:
    let
      version = toString cgroupsVersion;
      prefix = "kcpuv${version}";
    in
    {
      "cpu-view-cgroups-v${version}" = {
        description = ''
          Test CPU view virtualization with cgroups v${version}
        '';

        script =
          common.useMachine cgroupsVersion
          + ''
            @cpu_view_testct = nil
            vm_cpu_count = ${toString common.vmCpuCount}
            at_host_cpu_limit = vm_cpu_count * 100
          ''
          + (
            if includeAboveHost then
              ''
                above_host_cpu_limit = (vm_cpu_count + 2) * 100
              ''
            else
              ""
          )
          + ''

            def self.testct
              @cpu_view_testct ||= get_container_id('${prefix}')
            end

            configure_examples do |config|
              config.default_order = :defined
            end

            before(:suite) do
              ensure_kernel_machine
          ''
          + (
            if cgroupsVersion == 2 && ordinaryKernel != null then
              ''
                require 'json'
                evidence = JSON.parse(machine.succeeds(
                  'cat /run/booted-system/etc/vpsadminos/security-evidence.json'
                )[1])
                expect(evidence.fetch('kernelVersion')).to eq('${ordinaryKernel.version}')
                expect(evidence.fetch('kernelSourceRevision')).to eq('${ordinaryKernel.rev}')
                expect(machine.succeeds('uname -r')[1].strip).to eq('${ordinaryKernel.version}')
              ''
            else
              ""
          )
          + ''
              cleanup_containers_with_prefix('${prefix}')
              push_cpu_view_scripts

              machine.all_succeed(
                "osctl ct new --distribution alpine #{testct}",
                "osctl ct unset start-menu #{testct}",
                "osctl ct netif new bridge --link lxcbr0 #{testct} eth0",
                "osctl ct start #{testct}"
              )

              machine.wait_until_container_online(testct, timeout: 60)
              container_apk(machine, testct, 'add', 'python3', name: "Install Python in #{testct}")
            end

            after(:suite) do
              cleanup_containers_with_prefix('${prefix}')
            end

            # Containers without limits and without cpuset have the same view as the host
            def self.compare_exec(command)
              _, host_output = machine.succeeds(command)
              _, ct_output = machine.succeeds("osctl ct exec #{testct} #{command}")

              expect(host_output).to eq(ct_output)
            end

            def self.compare_runscript(script)
              _, host_output = machine.succeeds(script)
              _, ct_output = machine.succeeds("osctl ct runscript #{testct} #{script}")

              expect(host_output).to eq(ct_output)
            end

            def self.nolimit_checks
              it 'has unmodified /proc/stat' do
                compare_exec("cat /proc/stat | grep -P '^cpu\[\\d+\]* ' | awk '{ print $1; }'")
              end

              it 'has unmodified /proc/cpuinfo' do
                compare_exec('grep processor /proc/cpuinfo')
              end

              it 'has unmodified /sys/devices/system/cpu/online' do
                compare_exec('cat /sys/devices/system/cpu/online')
              end

              it 'has unmodified /sys/devices/system/cpuN' do
                compare_exec("find /sys/devices/system/cpu -maxdepth 1 -type d | grep -P '/cpu\\d+' | sort")
              end
            end

            describe 'Unlimited CPU view without cpuset' do
              before(:context) do
                machine.succeeds("osctl ct unset cpu-limit #{testct}")
                machine.succeeds("osctl ct cgparams unset #{testct} cpuset.cpus")
              end

              nolimit_checks

              it 'has identical nproc' do
                compare_exec('nproc')
              end

              it 'has identical getconf' do
                compare_exec('getconf _NPROCESSORS_ONLN')
              end

              it 'can get/set affinity' do
                compare_runscript('/scripts/sched_getaffinity.py')

                _, nolimit_affinity = machine.succeeds("osctl ct runscript #{testct} /scripts/sched_getaffinity.py")
                machine.succeeds("osctl ct runscript #{testct} /scripts/sched_setaffinity.py #{nolimit_affinity.strip}")
              end
            end

            # Containers with cpuset see all CPUs, except that nproc (sched_getaffinity())
            # takes the cpuset into account
            cpu_mask = '2,3,4'
            cpu_count = cpu_mask.split(',').count

            describe 'Unlimited CPU view with cpuset' do
              before(:context) do
                machine.succeeds("osctl ct unset cpu-limit #{testct}")
                machine.succeeds("osctl ct cgparams set #{testct} cpuset.cpus #{cpu_mask}")
              end

              it 'has configured cpuset' do
                ${
                  if cgroupsVersion == 2 then
                    ''
                      _, cpus = machine.succeeds("osctl ct exec #{testct} cat /sys/fs/cgroup/cpuset.cpus")
                    ''
                  else
                    ''
                      _, cpus = machine.succeeds("osctl ct exec #{testct} cat /sys/fs/cgroup/cpuset/cpuset.cpus")
                    ''
                }

                expect(cpus.strip).to eq('2-4')
              end

              nolimit_checks

              it 'affects nproc' do
                _, cpuset_nproc = machine.succeeds("osctl ct exec #{testct} nproc")

                expect(cpuset_nproc.strip.to_i).to eq(cpu_count)
              end

              it 'affects getconf' do
                _, cpuset_getconf = machine.succeeds("osctl ct exec #{testct} getconf _NPROCESSORS_ONLN")

                expect(cpuset_getconf.strip.to_i).to eq(cpu_count)
              end

              it 'can get/set affinity' do
                _, cpuset_affinity = machine.succeeds("osctl ct runscript #{testct} /scripts/sched_getaffinity.py")

                expect(cpuset_affinity.strip).to eq(cpu_mask)

                machine.succeeds("osctl ct runscript #{testct} /scripts/sched_setaffinity.py #{cpuset_affinity.strip}")
              end
            end

            def self.check_cpus(limit, cpu_count)
              before(:context) do
                if limit
                  machine.succeeds("osctl ct set cpu-limit #{testct} #{limit}")
                else
                  machine.succeeds("osctl ct unset cpu-limit #{testct}")
                end
              end

              it 'virtualizes view in /proc/stat' do
                cpu_lines = cpu_count.times.map { |i| "cpu#{i}" }.join("\n")
                _, limit_stat = machine.succeeds("osctl ct exec #{testct} cat /proc/stat | grep -P '^cpu\[\\d+\]* ' | awk '{ print $1; }'")

                expect(limit_stat.strip).to eq("cpu\n#{cpu_lines}")
              end

              it 'virtualizes view in /proc/cpuinfo' do
                _, limit_cpuinfo = machine.succeeds(
                  "osctl ct exec #{testct} grep processor /proc/cpuinfo",
                  timeout: 120
                )
                proc_count = limit_cpuinfo.strip.split("\n").count
                expect(proc_count).to eq(cpu_count)
              end

              it 'virtualizes /sys/devices/system/cpu/online' do
                _, limit_online = machine.succeeds("osctl ct exec #{testct} cat /sys/devices/system/cpu/online")

                cpu_mask = cpu_count > 1 ? "0-#{cpu_count - 1}" : '0'

                expect(limit_online.strip).to eq(cpu_mask)
              end

              it 'virtualizes /sys/devices/system/cpu/cpuN' do
                cpu_sys = cpu_count.times.map { |i| "/sys/devices/system/cpu/cpu#{i}" }.join("\n")

                _, limit_cpus = machine.succeeds("osctl ct exec #{testct} find /sys/devices/system/cpu -maxdepth 1 -type d | grep -P '/cpu\\d+' | sort")

                expect(limit_cpus.strip).to eq(cpu_sys)
              end

              it 'virtualizes nproc' do
                _, limit_nproc = machine.succeeds("osctl ct exec #{testct} nproc")

                expect(limit_nproc.to_i).to eq(cpu_count)
              end

              it 'virtualizes getconf' do
                _, limit_getconf = machine.succeeds("osctl ct exec #{testct} getconf _NPROCESSORS_ONLN")

                expect(limit_getconf.to_i).to eq(cpu_count)
              end

              it 'virtualizes sched_getaffinity()/sched_setaffinity()' do
                cpu_list = (0..(cpu_count - 1)).to_a.join(',')

                _, limit_affinity = machine.succeeds("osctl ct runscript #{testct} /scripts/sched_getaffinity.py")

                expect(limit_affinity.strip).to eq(cpu_list)

                machine.succeeds("osctl ct runscript #{testct} /scripts/sched_setaffinity.py #{limit_affinity.strip}")

                _, clipped_wide_affinity = machine.succeeds(
                  "osctl ct runscript #{testct} " \
                    "/scripts/sched_setaffinity_and_get.py 0-1023"
                )

                expect(clipped_wide_affinity.strip).to eq(cpu_list)

                if cpu_count < ${toString common.vmCpuCount}
                  extra_cpu = cpu_count
                  _, clipped_affinity = machine.succeeds(
                    "osctl ct runscript #{testct} " \
                      "/scripts/sched_setaffinity_and_get.py " \
                      "#{cpu_list},#{extra_cpu}"
                  )

                  expect(clipped_affinity.strip).to eq(cpu_list)

                  machine.fails(
                    "osctl ct runscript #{testct} " \
                      "/scripts/sched_setaffinity_and_get.py " \
                      "#{extra_cpu}"
                  )
                end
              end
            end

            describe 'CPU view without cpuset' do
              before(:context) do
                machine.succeeds("osctl ct cgparams unset #{testct} cpuset.cpus")
              end

              context 'with 300% limit' do
                check_cpus(300, 3)
              end

              context 'with 400% limit' do
                check_cpus(400, 4)
              end

              context 'with 250% limit' do
                check_cpus(250, 3)
              end

              context 'with 201% limit' do
                check_cpus(201, 3)
              end

              context 'with 200% limit' do
                check_cpus(200, 2)
              end

              context 'with 100% limit' do
                check_cpus(100, 1)
              end

              context 'with 50% limit' do
                check_cpus(50, 1)
              end

              context 'at host capacity' do
                check_cpus(at_host_cpu_limit, vm_cpu_count)
              end

          ''
          + (
            if includeAboveHost then
              ''
                context 'above host capacity' do
                  check_cpus(above_host_cpu_limit, vm_cpu_count)
                end
              ''
            else
              ""
          )
          + ''

              context 'with 500% limit' do
                check_cpus(500, 5)
              end

              context 'unset limit' do
                check_cpus(nil, vm_cpu_count)
              end
            end

            describe 'CPU view with cpuset' do
              before(:context) do
                machine.succeeds("osctl ct cgparams set #{testct} cpuset.cpus 2-5")
              end

              context 'with 300% limit' do
                check_cpus(300, 3)
              end

              context 'with 400% limit' do
                check_cpus(400, 4)
              end

              context 'with 250% limit' do
                check_cpus(250, 3)
              end

              context 'with 201% limit' do
                check_cpus(201, 3)
              end

              context 'with 200% limit' do
                check_cpus(200, 2)
              end

              context 'with 100% limit' do
                check_cpus(100, 1)
              end

              context 'with 50% limit' do
                check_cpus(50, 1)
              end

              context 'at host capacity' do
                check_cpus(at_host_cpu_limit, vm_cpu_count)
              end

          ''
          + (
            if includeAboveHost then
              ''
                context 'above host capacity' do
                  check_cpus(above_host_cpu_limit, vm_cpu_count)
                end
              ''
            else
              ""
          )
          + ''
            end
          ''
          + (if cgroupsVersion == 2 && nativeAffinity != null then nativeAffinityScript else "");
      };
    };
in
(mkCpuViewScript 1) // (mkCpuViewScript 2)
