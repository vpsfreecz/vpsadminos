# Baseline: Safe empty userspace from 9e13be53e3dafd8dfa8ff251919b432bbd04608e
#   with the original 6.12.48 kernel and module bytes bound in original48-boot.nix.
#   The production closure is not used.
# Purpose: Verify that a userspace switch preserves the original boot and module
#   tree, then exercise the captured 6.12.48.1 NFS operation-safety checks through
#   load and reversal.
# Target: The tested checkout's integrated 6.12.48 build 1, with manual livepatch
#   loading.
# Removal condition: Retire this test when this older-boot support boundary ends,
#   or when equivalent coverage verifies the real switch, original modules,
#   operation safety and reversal.
# Retirement evidence: Has not been established.
args:
let
  repositoryRoot = ../../../../..;
  system = args.system or builtins.currentSystem;
  pkgs = import args.pkgs { inherit system; };
  candidate = builtins.getFlake (toString repositoryRoot);
  originalBoot =
    args.testArgs.originalBoot or (throw "original48 upgrade: missing originalBoot binding");
  planPath = builtins.getEnv "VPSADMINOS_LIVEPATCH_PLAN";
  capturePath = builtins.getEnv "VPSADMINOS_LIVEPATCH_CAPTURE";
  rowId = builtins.getEnv "VPSADMINOS_LIVEPATCH_ROW_ID";
  qualification = import (repositoryRoot + "/tests/lib/livepatch-context.nix") {
    planJson = builtins.readFile planPath;
    captureJson = builtins.readFile capturePath;
    inherit rowId;
  };
  row = qualification.row;
  oracle =
    builtins.head
      (import (
        repositoryRoot
        + "/os/livepatches/batches/6.12.48/1/qualification/oracles/nfsd-sequence-reply-preflight.nix"
      )).oracles;
  adapter =
    import
      (
        repositoryRoot
        + "/os/livepatches/batches/6.12.48/1/qualification/helpers/nfsd-sequence-reply-preflight.nix"
      )
      {
        inherit pkgs qualification oracle;
      };
  candidateSystem = candidate.lib.vpsadminosSystem {
    inherit system;
    configuration = null;
    modules = [
      (repositoryRoot + "/tests/configs/vpsadminos/base.nix")
      (repositoryRoot + "/tests/configs/vpsadminos/livepatch.nix")
      ({ lib, ... }: {
        boot.kernelVersion = lib.mkForce "6.12.48";
        boot.kernelBuildRevision = lib.mkForce 1;
        boot.zfsBuiltin = lib.mkForce true;
        osctl.test-shell = {
          shells = 1;
          transport = "virtconsole";
        };
        services.live-patches = {
          enable = true;
          loadOnBoot = false;
          loadOnSwitch = false;
        };
        services.ebpf-livepatch.enable = false;
      })
    ]
    ++ adapter.modules;
  };
  target = candidateSystem.config.system.build.toplevel;
  boot = import ./original48-boot.nix {
    inherit originalBoot;
    candidate = target;
  };
  old = boot.os.config;
  rubyJson = import (repositoryRoot + "/tests/suite/kernel/livepatch-ruby-json.nix") {
    inherit (pkgs) lib;
  };
  base = import (repositoryRoot + "/tests/make-test.nix") (_: {
    name = "upgrade-livepatch-6.12.48-from-9e13be53e3da";
    description = "Original 6.12.48 boot, userspace switch and NFS livepatch reversal";
    tags = [ "upgrade" ];
    labels = {
      livepatch-regression = "excluded";
      livepatch-regression-reason = "configuration-bypassed";
    };
    attempts = 1;
    machines = {
      machine = {
        config = null;
        cpus = 4;
        cores = 4;
        memory = 8192;
        networks = adapter.targetNetworks;
        testShellTransport = "virtconsole";
      };
    }
    // adapter.extraMachines;
    testScript = ''
      require 'json'
      require 'shellwords'

      ROW = ${rubyJson row}
      ${import (repositoryRoot + "/tests/lib/livepatch-context-ruby.nix") {
        inherit qualification rubyJson;
      }}
      ORIGINAL_BOOT = ${rubyJson (boot.expected // { kernelPath = toString boot.kernel; })}
      ORIGINAL_NFS_NETWORK = ${rubyJson candidateSystem.config.networking.custom}
      ORIGINAL_NFS_ORACLE = ${rubyJson adapter.oracleScripts.operation-safety}

      configure_examples { |config| config.default_order = :defined }
      describe 'original 6.12.48 boot with candidate userspace', order: :defined do
        it 'preserves the original boot through switch, NFS load and native return' do
          # Keep the phases in one example: the first refusal stops the sequence.
          machine.start
          machine.wait_until_online
          @boot_id = machine.succeeds('cat /proc/sys/kernel/random/boot_id')[1].strip
          @booted = machine.succeeds('readlink -f /run/booted-system')[1].strip
          @native_tree = '${boot.kernel}/lib/modules/6.12.48'
          expect(@booted).to eq('${old.system.build.toplevel}')
          expect(machine.succeeds('readlink -f /run/current-system')[1].strip).to eq(@booted)
          machine.all_succeed(
            'test "$(uname -r)" = 6.12.48',
            'test ! -d /sys/kernel/livepatch || test -z "$(ls -A /sys/kernel/livepatch)"',
            "test \"$(sha256sum /run/booted-system/kernel | cut -d' ' -f1)\" = #{ORIGINAL_BOOT.fetch('imageSha256')}",
            "test \"$(zcat /proc/config.gz | sha256sum | cut -d' ' -f1)\" = #{ORIGINAL_BOOT.fetch('configSha256')}",
            "test \"$(sha256sum /sys/kernel/notes | cut -d' ' -f1)\" = #{ORIGINAL_BOOT.fetch('notesSha256')}",
            "test \"$(readlink -f /run/booted-system/kernel-modules/lib/modules/6.12.48)\" = #{@native_tree}",
            'test ! -e /lib/modules/6.12.48.1 && test ! -L /lib/modules/6.12.48.1',
          )
          puts "original48 baseline=${boot.baseline} snapshot=#{JSON.generate(ORIGINAL_BOOT)} boot_id=#{@boot_id} booted=#{@booted}"
          # Switch normally while retaining the original boot and module tree.
          machine.succeeds('${target}/bin/switch-to-configuration test', timeout: 480)
          expect(machine.succeeds('readlink -f /run/current-system')[1].strip).to eq('${target}')
          expect(machine.succeeds('readlink -f /run/booted-system')[1].strip).to eq(@booted)
          expect(machine.succeeds('cat /proc/sys/kernel/random/boot_id')[1].strip).to eq(@boot_id)
          machine.all_succeed(
            'test "$(uname -r)" = 6.12.48',
            'test ! -d /sys/kernel/livepatch || test -z "$(ls -A /sys/kernel/livepatch)"',
            "test \"$(readlink -f /run/booted-system/kernel-modules/lib/modules/6.12.48)\" = #{@native_tree}",
          )
          # Switching preserves networking; apply the adapter's declared test link.
          machine.succeeds("set -e\n#{ORIGINAL_NFS_NETWORK}", timeout: 10)
          server_link = JSON.parse(machine.succeeds('ip -j address show dev eth1', timeout: 10)[1]).fetch(0)
          expect(server_link.fetch('flags')).to include('UP')
          expect(server_link.fetch('addr_info').any? { |address|
            address['family'] == 'inet' &&
              address['local'] == '192.168.10.12' &&
              address['prefixlen'] == 24
          }).to be(true)
          # The candidate installs the intact documents; bind them after switching.
          @qualification = qualification_context
          # Run the existing separate-client oracle on the original boot.
          instance_eval(ORIGINAL_NFS_ORACLE, 'original48 NFS oracle')
          # Native return must preserve both boot authority and candidate userspace.
          expect(machine.succeeds('readlink -f /run/current-system')[1].strip).to eq('${target}')
          expect(machine.succeeds('readlink -f /run/booted-system')[1].strip).to eq(@booted)
          expect(machine.succeeds('cat /proc/sys/kernel/random/boot_id')[1].strip).to eq(@boot_id)
          machine.all_succeed(
            'test "$(uname -r)" = 6.12.48',
            "test \"$(readlink -f /run/booted-system/kernel-modules/lib/modules/6.12.48)\" = #{@native_tree}",
            'test ! -e /lib/modules/6.12.48.1 && test ! -L /lib/modules/6.12.48.1',
            'test ! -d /sys/kernel/livepatch || test -z "$(ls -A /sys/kernel/livepatch)"',
          )
          puts "VPSADMINOS_LIVEPATCH_OLDER_BOOT_RESULT #{JSON.generate({
            baseline: '${boot.baseline}', originalBoot: ORIGINAL_BOOT,
            bootId: @boot_id, booted: @booted, nativeTree: @native_tree,
            candidate: '${target}', qualification: @qualification.fetch('bindings'),
            identity: @qualification.fetch('capturedSet').fetch('members').fetch(0).fetch('identity'),
            nativeReturn: true,
          })}"
        end
      end
    '';
  }) (args // { configuration = null; });
  config = base.config // {
    machines = base.config.machines // {
      machine = base.config.machines.machine // {
        bootMode = "direct";
        kernel = "${boot.kernel}/bzImage";
        initrd = "${old.system.build.initialRamdisk}/initrd";
        toplevel = old.system.build.toplevel;
        squashfs = old.system.build.squashfs;
        kernelParams = old.boot.kernelParams ++ [
          "quiet"
          "panic=-1"
        ];
      };
    };
  };
in
assert system == "x86_64-linux";
assert builtins.getEnv "VPSADMINOS_ONLY_GENERIC_LIVEPATCH_QUALIFICATION" != "1";
assert planPath != "" && capturePath != "" && rowId != "";
assert qualification.planSet.kernelVersion == "6.12.48";
assert row.scope == "fix" && row.platformId == "amd" && row.oracleIds == [ oracle.id ];
assert toString candidateSystem.pkgs.path == toString candidate.inputs.nixpkgs.outPath;
assert builtins.length qualification.capturedSet.members == 1;
assert
  toString candidateSystem.config.system.build.livePatchModules."6.12.48.1"
  == (builtins.head qualification.capturedSet.members).identity.producer;
assert !candidateSystem.config.services.live-patches.loadOnBoot;
assert !candidateSystem.config.services.live-patches.loadOnSwitch;
{
  inherit config;
  json = pkgs.writeText "os-test-${config.name}.json" (builtins.toJSON config);
}
