import ../make-test.nix (
  { pkgs }:
  let
    inherit (import ../../os/packages/linux/available-kernels.nix { inherit (pkgs) lib; })
      stableKernelVersion
      ;
    mkMachine =
      unified:
      import ../machines/vpsadminos/with-tank.nix {
        inherit pkgs;
        config =
          {
            config,
            lib,
            pkgs,
            ...
          }:
          let
            kernel = config.boot.kernelPackage;
          in
          {
            system.vpsadminos.enableUnstable = lib.mkForce false;
            boot.kernelVersion = lib.mkForce stableKernelVersion;
            boot.enableUnifiedCgroupHierarchy = lib.mkForce unified;
            boot.extraModulePackages = [ (import ./rtnl-watchdog/fixture.nix { inherit kernel pkgs; }) ];
            osctl.oomd = {
              enable = true;
              settings = {
                load_enable = false;
                rtnl_diagnostics = {
                  enable = true;
                  # Leave time to attach before the fixture releases at nine seconds.
                  pending_seconds = 2;
                };
              };
            };
            boot.qemu = {
              memory = 4096;
              cpus = 4;
              cpu.cores = 4;
              cpu.threads = 1;
              cpu.sockets = 1;
            };
            environment.systemPackages = with pkgs; [
              rtnl-hold
              python3
              kmod
            ];
            environment.etc."rtnl-watchdog-test".source = ./rtnl-watchdog;
            environment.etc."rtnl-watchdog-test-busybox".source = "${pkgs.pkgsStatic.busybox}/bin/busybox";
            environment.etc."rtnl-hold-test".source = ./rtnl-hold;
            environment.etc."rtnl-analysis/rtnl_attribution.py".source = ../../tools/rtnl_attribution.py;
            environment.etc."rtnl-hold-kernel-release".text = kernel.modDirVersion;
          };
      };

    script =
      version:
      import ../lib/stable-kernel-livepatch-ruby.nix
      + ''
        def self.machine
          cgv${version}
        end

        describe 'on-demand global RTNL accounting on cgroup v${version}', order: :defined do
          before(:context) do
            machine.start
            machine.wait_for_osctl_pool('tank')
            machine.wait_until_online
            expect(machine.succeeds('cat /run/osctl/cgroup.version')[1].strip).to eq('${version}')
            assert_stable_kernel_livepatch(machine, machine.succeeds('cat /etc/rtnl-hold-kernel-release')[1].strip)
            machine.succeeds('sv stop osctl-oomd')
            machine.succeeds('modprobe rtnl_fixture')
          end

          it 'identifies a running container in the unified hierarchy' do
            _, output = machine.succeeds('python3 /etc/rtnl-hold-test/container.py')
            puts output
            expect(JSON.parse(output).fetch('id')).to eq('rtnl-test')
          end

          it 'charges only successful owners, excludes wait time and reports open holds' do
            _, output = machine.succeeds('python3 /etc/rtnl-hold-test/ownership.py')
            puts output
            expect(JSON.parse(output).fetch('coverage')).to eq('ok')
          end

          it 'compares paced and burst traffic with and without capture' do
            _, output = machine.succeeds('python3 /etc/rtnl-hold-test/load.py')
            puts output
            expect(JSON.parse(output).length).to eq(32)
          end

          it 'captures later holders automatically without activating either policy gate' do
            _, output = machine.succeeds('python3 /etc/rtnl-hold-test/diagnostics.py')
            puts output
            expect(JSON.parse(output).fetch('summary').fetch('result')).to eq('observed')
          end

          after(:context) do
            machine.succeeds('printf release > /proc/rtnl_monitor_fixture/release')
            machine.succeeds('rmmod rtnl_fixture')
            expect(machine.succeeds('dmesg')[1]).not_to match(/BUG:|Oops:|WARNING:.*rtnl/)
          end
        end
      '';
  in
  {
    name = "rtnl-hold";
    description = "Global RTNL hold attribution and loaded capture cost";
    tags = [ "ci" ];

    machines = {
      cgv1 = mkMachine false;
      cgv2 = mkMachine true;
    };
    testScripts = {
      hybrid.script = script "1";
      unified.script = script "2";
    };
  }
)
