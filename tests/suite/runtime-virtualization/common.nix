{
  pkgs,
  cgroupVersion,
  nativeVariant ? null,
}:
let
  lib = pkgs.lib;
  kernels = import ../../../os/packages/linux/available-kernels.nix { inherit lib; };
  hostProbe = pkgs.runCommandCC "runtime-interface-probe" { } ''
    mkdir -p $out/bin
    cc -O2 -Wall -Wextra -Werror ${./probe.c} -o $out/bin/runtime-probe
  '';
  sources = pkgs.runCommand "runtime-probe-sources.tar" { nativeBuildInputs = [ pkgs.gnutar ]; } ''
    tar -C ${./.} --exclude='*_spec.rb' -cf $out .
  '';
  prelude =
    builtins.replaceStrings
      [
        "@CGROUP_VERSION@"
        "@HOST_PROBE@"
        "@SOURCE_ARCHIVE@"
        "@KERNEL_VERSION@"
        "@KERNEL_REVISION@"
        "@NATIVE_IMAGE_ONLY@"
      ]
      [
        (toString cgroupVersion)
        "${hostProbe}/bin/runtime-probe"
        (toString sources)
        kernels.stableKernelVersion
        kernels.kernels.${kernels.stableKernelVersion}.rev
        (if nativeVariant == null then "false" else "true")
      ]
      (builtins.readFile ./common.rb);
  forDistro =
    distro:
    let
      families = map (path: (import path { inherit distro; }).scripts) [
        ./go
        ./node
        ./dotnet
        ./java
        ./beam
      ];
    in
    lib.foldl' (a: b: a // b) {
      "${distro}-interfaces" = builtins.replaceStrings [ "@DISTRO@" ] [ distro ] interfaceScript;
    } families;
  allScripts =
    (forDistro "ubuntu-24_04")
    // lib.optionalAttrs (cgroupVersion == 2) ((forDistro "ubuntu-lts") // (forDistro "arch"));
  scripts =
    if nativeVariant == null then
      lib.filterAttrs (name: _: !(lib.hasSuffix "-native-image" name)) allScripts
    else
      { "${nativeVariant}-native-image" = allScripts."${nativeVariant}-native-image"; };
  interfaceScript = ''
    before(:suite) do
      runtime_setup(distro: '@DISTRO@', family: 'interfaces')
    end

    describe '@DISTRO@ raw resource interfaces' do
      it 'observes the native host topology and wide-buffer affinity control' do
        data = runtime_host_interfaces
        expect(data.fetch('affinity')[0].fetch('errno')).to eq(22)
        expect(data.fetch('affinity')[1].fetch('cpus')).to eq([0, 1, 2, 3])
      end

      [:unlimited, :cpuset, :quota150, :constrained].each do |mode|
        [512, 1024].each do |memory|
          it "retains the configured CPU and static memory view for #{mode}/#{memory}MiB" do
            data = runtime_interfaces(mode: mode, memory_mib: memory)
            virtual = [:quota150, :constrained].include?(mode)
            ids = virtual ? [0, 1] : [0, 1, 2, 3]
            expected_affinity = virtual ? [0, 1] : (mode == :cpuset ? [2, 3] : ids)
            expect(data.fetch('affinity')[1].fetch('cpus')).to eq(expected_affinity)
            expect(data.fetch('affinity')[2].fetch('cpus')).to eq(expected_affinity)
            expect(data.fetch('cpuinfo_ids')).to eq(ids)
            expect(data.fetch('stat_ids')).to eq(ids)
            expect(data.fetch('online')).to eq(virtual ? '0-1' : '0-3')
            expect(data.fetch('possible')).to eq(virtual ? '0-1' : '0-255')
            expect(data.fetch('present')).to eq(virtual ? '0-1' : '0-3')
            expect(data.fetch('cpu_directories').sort).to eq(virtual ? ids : runtime_host_interfaces.fetch('cpu_directories').sort)
            unless mode == :unlimited
              expect(data.fetch('totalram')).to eq(memory * 1024 * 1024)
              expect(data.fetch('memtotal_bytes')).to eq(memory * 1024 * 1024)
              expect(data.fetch('totalswap')).to eq(0)
            else
              host = runtime_host_interfaces
              expect(data.fetch('totalram')).to eq(host.fetch('totalram'))
              expect(data.fetch('memtotal_bytes')).to eq(host.fetch('memtotal_bytes'))
            end
          end
        end
      end

      it 'accepts a short affinity buffer sufficient for the virtual mask' do
        data = runtime_interfaces(mode: :constrained)
        short = data.fetch('affinity').first
        expect(short.fetch('result')).to be >= 0
        expect(short.fetch('cpus')).to eq([0, 1])
      end

      %w[visible mixed disjoint].each do |mask|
        it "applies #{mask} affinity requests in a fresh virtual process" do
          data = runtime_interfaces(mode: :constrained, set_affinity: mask)
          expect(data.fetch('set_result')).to eq(mask == 'disjoint' ? -1 : 0)
          expect(data.fetch('set_errno')).to eq(mask == 'disjoint' ? 22 : 0)
          expect(data.fetch('after_set').fetch('cpus')).to eq([0, 1])
        end
      end
    end
  '';
in
{
  machine = {
    disks = [
      {
        type = "file";
        device = "{machine}-sda.img";
        size = "32G";
      }
    ];
    extraQemuOptions = [
      "-machine"
      "q35"
      "-smp"
      "cpus=4,maxcpus=256,cores=256,threads=1,sockets=1"
    ];
    config = { lib, ... }: {
      imports = [ ../../configs/vpsadminos/pool-tank.nix ];
      system.vpsadminos.enableUnstable = lib.mkForce false;
      boot.enableUnifiedCgroupHierarchy = cgroupVersion == 2;
      boot.qemu = {
        cpus = 4;
        cpu = {
          cores = 4;
          sockets = 1;
          threads = 1;
        };
        memory = 16384;
      };
      networking.lxcbr.enableDHCPServer = true;
      environment.systemPackages = [
        hostProbe
        pkgs.gnutar
        pkgs.util-linux
      ];
      system.extraDependencies = [ sources ];
    };
  };
  testScripts = lib.mapAttrs (_: script: { script = prelude + script; }) scripts;
  testScriptJobs = if nativeVariant == null then 2 else 1;
  tags = [ "runtime-virtualization" ];
  attempts = 1;
}
