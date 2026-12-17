import ../../../../make-test.nix (
  { pkgs }:
  let
    kernelVersion = "6.12.113";
    catalog = import ../../../../../os/packages/linux/available-kernels.nix {
      inherit (pkgs) lib;
    };
    kernel = catalog.kernels.${kernelVersion}.builds."1";
  in
  {
    name = "osctl-nfs-cancellation-legacy";
    description = "Forced stop with only per-filesystem NFS cancellation";
    tags = [ "ci" ];

    machine = import ../../../../machines/vpsadminos/with-tank.nix {
      inherit pkgs;
      config =
        { lib, pkgs, ... }:
        {
          system.vpsadminos.enableUnstable = lib.mkForce false;
          boot.kernelVersion = lib.mkForce kernelVersion;
          boot.kernelBuildRevision = lib.mkForce 1;
          boot.enableUnifiedCgroupHierarchy = false;
          services.live-patches.enable = false;
          services.nfs.server.enable = true;
          osctl.exportfs.enable = true;

          environment.etc."check-nfs-stop".source = pkgs.writeShellScript "check-nfs-stop" ''
            set -eux
            pid=$(osctl ct show -H -o init_pid client)
            dev=$(awk '$5 == "/mnt/nfs" {print $3}' "/proc/$pid/mountinfo")
            test -n "$dev"

            # Keep the superblock alive so the same control remains readable
            # after LXC has torn down the container's mount namespace.
            exec 9< "/proc/$pid/root/mnt/nfs"
            mkdir -p /run/client-sys
            nsenter -t "$pid" --net mount -t sysfs sysfs /run/client-sys
            nfs=/run/client-sys/fs/nfs
            test ! -e "$nfs/net/nfs_client/shutdown_tree"
            test ! -e "$nfs/net/nfs_client/shutdown"
            test "$(cat "$nfs/$dev/shutdown")" = 0

            osctl ct stop --kill client
            test "$(osctl ct show -H -o state client)" = stopped
            test "$(cat "$nfs/$dev/shutdown")" = 1
          '';
        };
    };

    testScript = ''
      require 'json'

      def mount_export
        machine.wait_until_succeeds(
          'osctl ct exec client timeout 15 mount -t nfs -o vers=3,proto=tcp,nolock,retry=0 ' \
            '10.0.0.10:/srv/export /mnt/nfs',
          timeout: 90,
        )
      end

      before(:suite) do
        machine.start
        machine.wait_for_osctl_pool('tank')
        machine.wait_until_online
        boot = JSON.parse(machine.succeeds('cat /run/booted-system/etc/vpsadminos/security-evidence.json')[1])
        expect(boot.fetch('kernelVersion')).to eq('${kernelVersion}')
        expect(boot.fetch('kernelSourceRevision')).to eq('${kernel.rev}')
        machine.succeeds('grep -w freezer /proc/self/cgroup')

        machine.all_succeed(
          'osctl ct new --distribution alpine client',
          'osctl ct unset start-menu client',
          'osctl ct netif new bridge --link lxcbr0 --no-dhcp client eth0',
          'osctl ct netif ip add client eth0 192.168.1.21/24',
          'osctl ct set dns-resolver client 1.1.1.1',
          'osctl ct start client',
        )
        machine.wait_until_container_online('client', timeout: 60)
        container_apk(machine, 'client', 'update', name: 'Update APK indexes')
        container_apk(machine, 'client', 'add', 'nfs-utils', name: 'Install NFS utilities')
        machine.all_succeed(
          'osctl ct exec client mkdir -p /mnt/nfs',
          'mkdir -p /srv/export',
          'chmod 0777 /srv/export',
          'osctl-exportfs server new --address 10.0.0.10 server',
          'osctl-exportfs export add --directory /srv/export --host 192.168.1.21/32 --options fsid=1234,rw,no_root_squash server',
          'osctl-exportfs server start server',
        )
      end

      describe 'per-filesystem NFS cancellation' do
        it 'cancels the old mount on forced stop and permits fresh I/O after start' do
          mount_export
          machine.succeeds('unshare --mount /etc/check-nfs-stop', timeout: 60)
          machine.succeeds('osctl ct start client', timeout: 60)
          mount_export
          machine.succeeds("osctl ct exec client sh -c 'echo restarted > /mnt/nfs/result'")
          expect(machine.succeeds('cat /srv/export/result')[1].strip).to eq('restarted')
          machine.succeeds('osctl ct exec client umount /mnt/nfs')
        end
      end
    '';
  }
)
