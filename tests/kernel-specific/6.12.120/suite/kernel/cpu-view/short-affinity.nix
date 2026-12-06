import ../../../../../make-template.nix (
  { kernelVersion }:
  {
    instance = kernelVersion;
    test =
      { pkgs }:
      let
        inherit (pkgs) lib;
        common = import ../../../../../suite/kernel/vpsadminos/common.nix { inherit pkgs; };
        availableKernels = import ../../../../../../os/packages/linux/available-kernels.nix {
          inherit lib;
        };
        kernel = availableKernels.kernels.${kernelVersion};
        releases = map (ordinal: "${kernelVersion}.${toString ordinal}") (lib.range 1 1);

        # Follow the existing static compat-sysinfo probe: the native Go compiler
        # emits both ABIs without a cross libc or a guest compiler.
        probes = pkgs.stdenvNoCC.mkDerivation {
          pname = "sched-getaffinity-to-json";
          version = "1";
          dontUnpack = true;
          strictDeps = true;
          nativeBuildInputs = [ pkgs.go ];
          CGO_ENABLED = "0";
          GOOS = "linux";
          GO111MODULE = "off";
          GOTOOLCHAIN = "local";

          buildPhase = ''
            export GOCACHE="$TMPDIR/go-cache"
            for arch in amd64 386; do
              GOARCH="$arch" go build -p "$NIX_BUILD_CORES" -trimpath \
                -ldflags=-linkmode=internal -o "affinity-$arch" \
                ${../../../../../suite/kernel/vpsadminos/sched-getaffinity-to-json.go}
            done
          '';

          installPhase = ''
            install -Dm755 affinity-amd64 $out/bin/affinity-amd64
            install -Dm755 affinity-386 $out/bin/affinity-386
          '';
        };
      in
      {
        name = "kernel-cpu-view-short-affinity";
        description = "Native and livepatched short-buffer CPU affinity on 6.12.120";
        tags = [ "ci" ];

        # This regression needs the exact numbered-livepatch target, which the
        # moving stable selector cannot provide. Keep the 6.18 CPU-view tests intact.
        machine = common.mkMachine {
          cgroupsVersion = 2;
          extraConfig =
            { lib, ... }:
            {
              system.vpsadminos.enableUnstable = lib.mkForce false;
              # Keep this exact target under foreign captures so the regression
              # inventory excludes it as configuration-bypassed.
              boot.kernelVersion = lib.mkForce kernelVersion;
              boot.qemu.extraQemuOptions = [
                "-machine"
                "smp.cpus=8,smp.maxcpus=128,smp.cores=128,smp.threads=1,smp.sockets=1"
              ];
              services.live-patches.enable = false;
            };
        };

        testScript = ''
          require 'json'

          configure_examples do |config|
            config.default_order = :defined
          end

          before(:suite) do
            machine.start
            machine.wait_for_osctl_pool('tank')
            machine.wait_until_online

            evidence = JSON.parse(machine.succeeds(
              'cat /run/booted-system/etc/vpsadminos/security-evidence.json'
            )[1])
            expect(evidence.fetch('kernelVersion')).to eq('${kernelVersion}')
            expect(evidence.fetch('kernelSourceRevision')).to eq('${kernel.rev}')
            expect(machine.succeeds('uname -m')[1].strip).to eq('x86_64')
            expect(machine.succeeds('cat /sys/devices/system/cpu/possible')[1].strip).to eq('0-127')
            expect(machine.succeeds('cat /sys/devices/system/cpu/present')[1].strip).to eq('0-7')
            expect(machine.succeeds('cat /sys/devices/system/cpu/online')[1].strip).to eq('0-7')

            admission_path = '/etc/livepatch-regression/admission.json'
            admission_status, = machine.execute("test -e #{admission_path}")
            @patched = admission_status == 0
            if @patched
              admission = JSON.parse(machine.succeeds("cat #{admission_path}")[1])
              expected_releases = ${builtins.toJSON releases}
              expect(admission.fetch('schemaVersion')).to eq(1)
              expect(admission.fetch('kernelVersion')).to eq('${kernelVersion}')
              expect(admission.fetch('setId')).to eq('${kernelVersion}.1')
              expect(admission.fetch('tipRelease')).to eq('${kernelVersion}.1')
              expect(admission.fetch('plan').fetch('id')).to eq('${kernelVersion}.1')
              expect(admission.fetch('plan').fetch('members').map { |m| m.fetch('release') }).to eq(expected_releases)
              expect(admission.fetch('captured').fetch('id')).to eq('${kernelVersion}.1')
              expect(admission.fetch('captured').fetch('members').map { |m| m.fetch('release') }).to eq(expected_releases)
              # The existing gate verifies exact captured module bytes and the full
              # enabled, converged, additive inventory before test-shell readiness.
              machine.succeeds('test -f /run/livepatch-regression/verified')
              expect(machine.succeeds('uname -r')[1].strip).to eq('${kernelVersion}.1')
            else
              expect(machine.succeeds('uname -r')[1].strip).to eq('${kernelVersion}')
              machine.succeeds('test -z "$(find /sys/kernel/livepatch -mindepth 1 -maxdepth 1 -type d -print)"')
            end

            machine.mkdir_p('/scripts')
            %w[amd64 386].each do |arch|
              machine.push_file('${probes}/bin/affinity-' + arch, '/scripts/affinity-' + arch)
              machine.succeeds("chmod 0755 /scripts/affinity-#{arch}")
            end

            @testct = get_container_id('kcpu-short')
            machine.all_succeed(
              "osctl ct new --distribution alpine #{@testct}",
              "osctl ct unset start-menu #{@testct}",
              "osctl ct netif new bridge --link lxcbr0 #{@testct} eth0",
              "osctl ct set cpu-limit #{@testct} 400",
              "osctl ct start #{@testct}"
            )
            machine.wait_until_container_online(@testct, timeout: 60)
            %w[possible online].each do |view|
              expect(machine.succeeds(
                "osctl ct exec #{@testct} cat /sys/devices/system/cpu/#{view}"
              )[1].strip).to eq('0-3')
            end
          end

          after(:suite) do
            machine.succeeds("osctl ct del -f --prune #{@testct}") if @testct
          end

          describe 'quota-four affinity on a 128-possible-CPU host' do
            { 'amd64' => 64, '386' => 32 }.each do |arch, word_bits|
              it "observes the exact short-buffer contract for #{arch}" do
                probe = lambda do |size|
                  # A missing binary, an unsupported ABI or a broken container is
                  # a setup failure: only a completed probe can report EINVAL.
                  data = JSON.parse(machine.succeeds(
                    "osctl ct runscript #{@testct} /scripts/affinity-#{arch} #{size}"
                  )[1])
                  expect(data.fetch('word_bits')).to eq(word_bits)
                  expect(data.fetch('requested_bytes')).to eq(size)
                  data
                end

                wide = probe.call(16)
                expect(wide.fetch('return_value')).to eq(16)
                expect(wide.fetch('errno')).to eq(0)
                expect(wide.fetch('cpus')).to eq([0, 1, 2, 3])

                short = probe.call(8)
                if @patched
                  expect(short.fetch('return_value')).to eq(8)
                  expect(short.fetch('errno')).to eq(0)
                  expect(short.fetch('cpus')).to eq([0, 1, 2, 3])
                else
                  # This exact native defect is a green observation, not an xfail
                  # that could absorb unrelated setup or syscall failures.
                  expect(short.fetch('return_value')).to eq(-1)
                  expect(short.fetch('errno')).to eq(22)
                  expect(short.fetch('cpus')).to eq([])
                end
              end
            end
          end
        '';
      };
  }
)
