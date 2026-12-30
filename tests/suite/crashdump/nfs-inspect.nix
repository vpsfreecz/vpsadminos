let
  network = [
    { type = "user"; }
    { type = "socket"; }
  ];

  serverAddress = "192.168.10.12";
  crasherAddress = "192.168.10.11";
  exportPath = "/storage/vpsfree.cz/crashdump";
in
import ../../make-test.nix (
  { pkgs }:
  {
    name = "crashdump-nfs-inspect";
    schedulingCost = 5;

    description = ''
      Test that the crash initrd can mount a ZFS sharenfs NFSv4 export and
      upload dmesg plus crash inspection data
    '';

    tags = [ "ci" ];

    machines = {
      server =
        import ../../machines/vpsadminos/with-tank.nix {
          inherit pkgs;
          config =
            { config, lib, ... }:
            {
              networking.hostName = "server";
              networking.custom = ''
                ip addr add ${serverAddress}/24 dev eth1
                ip link set eth1 up
              '';

              services.nfs.server = {
                enable = true;
                nfsd.port = 2049;
                # The 6.12.48 client supports only NFSv4.0, which nfs-utils disables by default.
                nfsd.allowedVersions = lib.optional (config.boot.kernelVersion == "6.12.48") "4.0";
                mountdPort = 20048;
                statdPort = 662;
                lockdPort = 32769;
              };

              networking.firewall.allowedTCPPorts = [
                111
                662
                2049
                20048
                32769
              ];
              networking.firewall.allowedUDPPorts = [
                111
                662
                2049
                20048
                32769
              ];

              boot.zfs.pools.tank.datasets."vpsfree.cz/crashdump".properties = {
                mountpoint = exportPath;
                sharenfs = "rw=${crasherAddress}/32,no_root_squash";
              };
            };
        }
        // {
          networks = network;
        };

      crasher =
        import ../../machines/vpsadminos/with-empty.nix {
          inherit pkgs;
          config =
            { ... }:
            {
              networking.hostName = "crasher";
              networking.custom = ''
                ip addr add ${crasherAddress}/24 dev eth1
                ip link set eth1 up
              '';

              boot.kernelModules = [
                "lockd"
                "netfs"
                "nfs"
                "nfsv4"
                "sunrpc"
              ];

              boot.initrd = {
                kernelModules = [
                  "lockd"
                  "netfs"
                  "nfs"
                  "nfsv4"
                  "sunrpc"
                ];

                network = {
                  enable = true;
                  useDHCP = false;
                  setClock = false;
                  customSetupCommands = ''
                    if grep -q this_is_a_crash_kernel /proc/cmdline ; then
                      echo "Configuring crashdump NFS test network"
                      ip addr add ${crasherAddress}/24 dev eth1
                      ip link set eth1 up
                    fi
                  '';
                };

                extraUtilsCommands = ''
                  copy_bin_and_libs ${pkgs.nfs-utils}/bin/mount.nfs
                '';
              };

              boot.crashDump = {
                enable = true;
                inspect.enable = true;
                kernelParams = [ "console=ttyS0" ];
                commands = ''
                  date=$(date +%Y%m%dT%H%M%S)
                  mountpoint="/mnt/crashdump"
                  target="$mountpoint/crasher/$date"
                  server="${serverAddress}:${exportPath}"

                  echo "Crash initrd NFS upload test"
                  echo "open files limit: $(ulimit -n)"

                  if [ -e /proc/vmcore ] ; then
                    ls -l /proc/vmcore
                  else
                    echo "/proc/vmcore is missing"
                  fi

                  mkdir -p "$mountpoint"

                  echo "Mounting NFS"
                  mount.nfs -v -o vers=4 "$server" "$mountpoint" \
                    || fail "Unable to mount NFS share"

                  echo "Target dir $target"
                  mkdir -p "$target"

                  echo "Saving metadata"
                  uname -r > "$target/kernel-version"
                  cat /proc/cmdline > "$target/cmdline"

                  echo "Dumping dmesg"
                  makedumpfile --dump-dmesg /proc/vmcore "$target/dmesg"
                  rc=$?
                  echo "makedumpfile exited with $rc"
                  [ "$rc" = 0 ] || fail "Unable to dump dmesg"

                  echo "Collecting crash inspection data"
                  mkdir -p "$target/inspect"
                  if crash-collect "$target/inspect"; then
                    echo 0 > "$target/inspect.exit-status"
                    echo "crash-collect exited with 0"
                  else
                    rc=$?
                    echo "$rc" > "$target/inspect.exit-status"
                    echo "crash-collect failed with $rc"
                    fail "Unable to collect crash inspection data"
                  fi

                  echo "Syncing filesystems"
                  sync

                  echo "Rebooting"
                  reboot -f
                '';
              };
            };
        }
        // {
          networks = network;
        };
    };

    testScript = ''
      require 'shellwords'

      SERVER_ADDRESS = '${serverAddress}'
      CRASHER_ADDRESS = '${crasherAddress}'
      EXPORT_PATH = '${exportPath}'

      message = 'hello crash kernel nfs inspect test'
      crash_command_timeout = 20 * 60

      def self.observe_nfs_mount_failure(test_machine, command)
        # Public execute can boot a stopped peer. Use only its existing worker
        # shell, without starting or waiting for it, even if it dies after checking.
        shell = test_machine.__send__(:current_shell)
        deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 15
        timeout_message = 'Timeout occurred while observing failed NFS mount'
        bounded = "{ #{command}\n} 2>&1 | head -c 8192"
        status, output = shell.__send__(:with_deadline, deadline, timeout_message) do
          shell.__send__(:mutex).synchronize do
            test_machine.raise_if_kernel_failed!
            raise 'peer or active shell is unavailable' unless test_machine.running? && shell.up?

            shell.__send__(
              :execute_command,
              "timeout -k 1 12 bash -o pipefail -c #{Shellwords.escape(bounded)}",
              timeout: 15,
              deadline: deadline,
              timeout_message: timeout_message
            )
          end
        end
        partial = status != 0 || output.empty? || output.bytesize >= 8192
        puts "NFS mount-failure observation machine=#{test_machine.name} status=#{status} partial=#{partial}"
        puts output.byteslice(0, 8192)
      rescue StandardError => error
        begin
          warn "NFS mount-failure observation unavailable machine=#{test_machine.name}: #{error.class}: #{error.message}".byteslice(0, 1024)
        rescue StandardError
          # Diagnostics and logging must not replace the original mount failure.
        end
      end

      def self.latest_crash_dir
        _, path = server.succeeds(
          "find #{Shellwords.escape(EXPORT_PATH)}/crasher -mindepth 1 -maxdepth 1 -type d | sort | tail -n 1"
        )
        path.strip
      end

      def self.wait_for_uploaded_crash
        server.wait_until_succeeds(<<~CMD, timeout: 180)
          target=$(find #{Shellwords.escape(EXPORT_PATH)}/crasher -mindepth 1 -maxdepth 1 -type d | sort | tail -n 1)
          test -n "$target"
          test -s "$target/dmesg"
          test -f "$target/kernel-version"
          test -f "$target/cmdline"
          test -f "$target/inspect.exit-status"
          test -f "$target/inspect/status"
          test -f "$target/inspect/manifest"
          test -f "$target/inspect/timings"
          test -f "$target/inspect/tasks.txt"
          test -f "$target/inspect/bt-active.txt"
        CMD
      end

      def self.expect_crash_kernel_loaded(test_machine)
        _, loaded = test_machine.succeeds('cat /sys/kernel/kexec_crash_loaded')

        if loaded.strip != '1'
          test_machine.succeeds('sv status crashdump || true')
          test_machine.succeeds('tail -n 200 /var/log/crashdump/current || true')
          test_machine.succeeds('dmesg | grep -Ei "crash|kexec|reserve|memory" || true')
        end

        expect(loaded.strip).to eq('1')
      end

      describe 'crashdump NFS inspect upload', order: :defined do
        it 'exports the crashdump dataset over ZFS sharenfs' do
          server.start
          server.wait_for_osctl_pool('tank')
          server.wait_for_service('nfsd')
          server.wait_until_succeeds("test -d #{Shellwords.escape(EXPORT_PATH)}", timeout: 60)
          server.succeeds('zfs share -a', timeout: 60)
          server.wait_until_succeeds(
            "exportfs -v | tr '\\n\\t' '  ' | grep -F #{Shellwords.escape(EXPORT_PATH)} | grep -F #{Shellwords.escape(CRASHER_ADDRESS)}",
            timeout: 60
          )
        end

        it 'starts the crashdump client' do
          crasher.start
          crasher.wait_for_service('crashdump')
        end

        it 'has network connectivity between both machines' do
          server.wait_until_succeeds("ping -c 1 #{CRASHER_ADDRESS}", timeout: 60)
          crasher.wait_until_succeeds("ping -c 1 #{SERVER_ADDRESS}", timeout: 60)
        end

        it 'mounts and writes to NFS from the booted system' do
          crasher.succeeds("mkdir -p /mnt/host-nfs-check")
          begin
            crasher.succeeds(
              "mount.nfs -v -o vers=4 #{SERVER_ADDRESS}:#{Shellwords.escape(EXPORT_PATH)} /mnt/host-nfs-check",
              timeout: 60
            )
          rescue StandardError
            observe_nfs_mount_failure(server, <<~SH)
              rc=0
              date --iso-8601=ns || rc=$?
              for path in /proc/fs/nfsd/versions /proc/fs/nfsd/threads /proc/fs/nfsd/portlist /proc/fs/nfsd/v4_end_grace /proc/net/rpc/nfsd; do
                printf '%s\\n' "$path"
                cat "$path" || rc=$?
              done
              printf 'NFS/RPC kernel messages (last 40 matching lines)\\n'
              dmesg | grep -Ei '(^|[^[:alnum:]_])(nfs|nfsd|rpc|sunrpc)([^[:alnum:]_]|$)' | tail -n 40 || rc=$?
              exit "$rc"
            SH
            observe_nfs_mount_failure(crasher, <<~SH)
              rc=0
              date --iso-8601=ns || rc=$?
              uname -r || rc=$?
              printf 'NFS client modules\\n'
              grep -E '^(nfs|nfsv4|sunrpc|lockd|netfs) ' /proc/modules || rc=$?
              printf 'NFS filesystem registration\\n'
              grep -E '(^|[[:space:]])nfs4?$' /proc/filesystems || rc=$?
              printf 'mount.nfs helper path and SHA256\\n'
              helper=$(command -v mount.nfs) || rc=$?
              printf '%s\\n' "$helper"
              if [ -n "$helper" ]; then
                readlink -f "$helper" || rc=$?
                sha256sum "$helper" || rc=$?
              fi
              printf '/proc/net/rpc/nfs\\n'
              cat /proc/net/rpc/nfs || rc=$?
              printf 'NFS/RPC kernel messages (last 40 matching lines)\\n'
              dmesg | grep -Ei '(^|[^[:alnum:]_])(nfs|nfsd|rpc|sunrpc)([^[:alnum:]_]|$)' | tail -n 40 || rc=$?
              exit "$rc"
            SH
            raise
          end
          crasher.succeeds("printf '%s\n' host-stage > /mnt/host-nfs-check/host-stage.txt")
          crasher.succeeds("umount /mnt/host-nfs-check")

          expect(server.succeeds("cat #{Shellwords.escape(EXPORT_PATH)}/host-stage.txt")[1].strip)
            .to eq('host-stage')
        end

        it 'loads the crash kernel and uploads inspection data' do
          expect_crash_kernel_loaded(crasher)
          crasher.execute("echo #{Shellwords.escape(message)} > /dev/kmsg")

          crasher.allow_kernel_failure(/Kernel panic - not syncing: sysrq triggered crash/) do
            begin
              crasher.execute('echo c > /proc/sysrq-trigger', timeout: crash_command_timeout)
            rescue OsVm::MachineShellClosed
            else
              fail 'Expected machine shell to be closed'
            end

            crasher.wait_for_console_text(/crash-collect: synced sys\.txt/, timeout: 5 * 60)
            target = latest_crash_dir
            server.succeeds("test -s #{Shellwords.escape(target)}/inspect/sys.txt")

            crasher.wait_for_console_text(/crash-collect: synced tasks\.txt/, timeout: 5 * 60)
            wait_for_uploaded_crash
            target = latest_crash_dir

            expect(target).not_to eq("")
            expect(server.succeeds("cat #{Shellwords.escape(target)}/inspect.exit-status")[1].strip)
              .to eq('0')

            server.succeeds("grep -F #{Shellwords.escape(message)} #{Shellwords.escape(target)}/dmesg")
            server.succeeds("grep -F 'vmcore=/proc/vmcore' #{Shellwords.escape(target)}/inspect/manifest")
            server.succeeds("grep -F 'profile=essential' #{Shellwords.escape(target)}/inspect/manifest")
            server.succeeds("grep -F 'session 0' #{Shellwords.escape(target)}/inspect/status")
            server.succeeds("grep -F 'tasks.txt 0' #{Shellwords.escape(target)}/inspect/status")
            server.succeeds("grep -F 'bt-active.txt 0' #{Shellwords.escape(target)}/inspect/status")
            server.succeeds("grep -E '^session start=[0-9]+ end=[0-9]+ duration=[0-9]+s$' #{Shellwords.escape(target)}/inspect/timings")
            server.fails("test -e #{Shellwords.escape(target)}/inspect/ps.txt")
            server.fails("test -e #{Shellwords.escape(target)}/inspect/ps-active.txt")
            server.fails("test -e #{Shellwords.escape(target)}/inspect/ps-last-run.txt")
            server.fails("test -e #{Shellwords.escape(target)}/inspect/bt-sleeping-interruptible.txt")
          end
        end
      end
    '';
  }
)
