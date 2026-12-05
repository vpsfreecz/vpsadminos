import ../../../../make-test.nix (
  { pkgs }:
  let
    kernelVersion = "6.12.48";
    availableKernels = import ../../../../../os/packages/linux/available-kernels.nix {
      inherit (pkgs) lib;
    };
    # This retained regression targets the original catalogue build revision.
    kernel = availableKernels.kernels.${kernelVersion}.builds."1";
    livepatchPlanPath = builtins.getEnv "VPSADMINOS_LIVEPATCH_PLAN";
    livepatchSetId = builtins.getEnv "VPSADMINOS_LIVEPATCH_SET_ID";
    expectedKernelRelease =
      if livepatchPlanPath == "" && livepatchSetId == "" then
        kernelVersion
      else if livepatchPlanPath == "" || livepatchSetId == "" then
        throw "VPSADMINOS_LIVEPATCH_PLAN and VPSADMINOS_LIVEPATCH_SET_ID must be set together"
      else
        let
          plan = builtins.fromJSON (builtins.readFile livepatchPlanPath);
          matchingSets =
            if (plan.schemaVersion or null) != 1 then
              throw "livepatch plan schemaVersion must be 1"
            else if !builtins.isList (plan.sets or null) then
              throw "livepatch plan sets must be a list"
            else
              builtins.filter (
                candidate: builtins.isAttrs candidate && (candidate.id or null) == livepatchSetId
              ) plan.sets;
          selectedSet =
            if builtins.length matchingSets == 1 then
              builtins.head matchingSets
            else
              throw "livepatch plan must contain exactly one set matching VPSADMINOS_LIVEPATCH_SET_ID";
          selectedKernelVersion = selectedSet.kernelVersion or null;
          selectedTipRelease = selectedSet.tipRelease or null;
        in
        if selectedKernelVersion != kernelVersion then
          throw "livepatch plan set kernelVersion does not match the test target"
        else if !builtins.isString selectedTipRelease || selectedTipRelease == "" then
          throw "livepatch plan set tipRelease must be a nonempty string"
        else
          selectedTipRelease;
  in
  {
    name = "osctl-lxcbr-fdb-${kernelVersion}";

    description = ''
      Linux ${kernelVersion} lxcbr0 MAC and local FDB lifetime
    '';

    tags = [ "kernel-specific" ];

    machine = import ../../../../machines/vpsadminos/with-tank.nix {
      inherit pkgs;
      config =
        { lib, ... }:
        {
          boot.kernelVersion = lib.mkForce kernelVersion;
          boot.kernelBuildRevision = lib.mkForce 1;
          services.live-patches.enable = lib.mkDefault false;
        };
    };

    testScript = ''
      require 'json'

      def assert_lxcbr_state(expected_mac)
        link = JSON.parse(machine.succeeds('ip -j -d link show dev lxcbr0')[1]).fetch(0)
        expect(link.fetch('address')).to eq(expected_mac)
        expect(link.fetch('flags')).to include('PROMISC')
        expect(link.fetch('promiscuity')).to be > 0
        expect(link.dig('linkinfo', 'info_data', 'vlan_filtering')).to eq(0)

        raw_fdb = machine.succeeds('bridge -j -d fdb show br lxcbr0')[1]
        puts "lxcbr0 FDB: #{raw_fdb}"
        local_entries = JSON.parse(raw_fdb).select do |entry|
          entry.fetch('mac') == expected_mac &&
            entry.fetch('ifname') == 'lxcbr0' &&
            entry.fetch('master') == 'lxcbr0' &&
            entry.fetch('state') == 'permanent' &&
            entry.fetch('flags') == [] &&
            !entry.key?('vlan')
        end
        expect(local_entries.length).to eq(1)
      end

      machine.start
      machine.wait_for_osctl_pool('tank')
      machine.wait_until_online
      machine.succeeds('test "$(uname -r)" = ${expectedKernelRelease} && uname -r')
      machine.succeeds(
        "grep -F '" \
          '"kernelSourceRevision":"${kernel.rev}"' \
          "' /etc/vpsadminos/security-evidence.json",
      )

      bridge_mac = machine.succeeds(
        'test "$(cat /sys/class/net/lxcbr0/addr_assign_type)" = 3 && ' \
          'cat /sys/class/net/lxcbr0/address',
      )[1].strip
      assert_lxcbr_state(bridge_mac)

      %w[lxcbr-fdb-1 lxcbr-fdb-2].each_with_index do |ct, i|
        machine.all_succeed(
          "osctl ct new --distribution alpine #{ct}",
          "osctl ct unset start-menu #{ct}",
          "osctl ct netif new bridge --link lxcbr0 --no-dhcp #{ct} eth0",
          "osctl ct netif ip add #{ct} eth0 192.168.1.#{31 + i}/24",
          "osctl ct set dns-resolver #{ct} 1.1.1.1",
          "osctl ct start #{ct}",
        )
        machine.wait_until_container_online(ct, timeout: 60)
      end

      assert_lxcbr_state(bridge_mac)

      machine.succeeds('osctl ct del -f --prune lxcbr-fdb-1')
      assert_lxcbr_state(bridge_mac)
      machine.wait_until_container_online('lxcbr-fdb-2', timeout: 60)

      machine.succeeds('osctl ct del -f --prune lxcbr-fdb-2')
      assert_lxcbr_state(bridge_mac)
    '';
  }
)
