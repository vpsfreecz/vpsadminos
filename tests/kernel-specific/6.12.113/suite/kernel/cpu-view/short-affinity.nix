import ../../../../../make-test.nix (
  { pkgs }:
  let
    inherit (pkgs) lib;
    common = import ../../../../../suite/kernel/vpsadminos/common.nix { inherit pkgs; };
    kernelVersion = "6.12.113";
    availableKernels = import ../../../../../../os/packages/linux/available-kernels.nix {
      inherit lib;
    };
    kernelBuildRevision = 1;
    kernel = availableKernels.kernels.${kernelVersion}.builds.${toString kernelBuildRevision};
    expectedAdmission = import ../../../ordinary-livepatch.nix { inherit lib; };

    probes = import ../../../../../suite/kernel/vpsadminos/sched-getaffinity-probes.nix {
      inherit pkgs;
    };
  in
  {
    name = "kernel-cpu-view-short-affinity";
    schedulingCost = 1;
    description = "Native and livepatched short-buffer CPU affinity on 6.12.113";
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
          boot.kernelBuildRevision = lib.mkForce kernelBuildRevision;
          boot.qemu.extraQemuOptions = [
            "-machine"
            "smp.cpus=8,smp.maxcpus=128,smp.cores=128,smp.threads=1,smp.sockets=1"
          ];
          services.live-patches.enable = false;
        };
    };

    testScript = ''
      require 'json'

      ${builtins.readFile ../../../ordinary_livepatch.rb}

      expected_admission = JSON.parse(<<~'LIVEPATCH_ADMISSION')
        ${builtins.toJSON expectedAdmission}
      LIVEPATCH_ADMISSION
      admission_proof = OrdinaryLivepatch113.new(expected_admission)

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

        admission_proof.verify!(machine)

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
              admission_proof.verify!(machine)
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
            if admission_proof.affinity_fixed?
              expect(short.fetch('return_value')).to eq(8)
              expect(short.fetch('errno')).to eq(0)
              expect(short.fetch('cpus')).to eq([0, 1, 2, 3])
            else
              # Native and admitted .6 retain this exact defect observation;
              # admission still distinguishes those boots. Never an xfail.
              expect(short.fetch('return_value')).to eq(-1)
              expect(short.fetch('errno')).to eq(22)
              expect(short.fetch('cpus')).to eq([])
            end
          end
        end
      end
    '';
  }
)
