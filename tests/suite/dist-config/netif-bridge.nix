import ../../make-test.nix (
  { pkgs }:
  {
    name = "dist-config-netif-bridge";
    schedulingCost = 5;
    description = "Guest networkd owns static bridge addresses and default routes";
    tags = [ "ci" ];
    machine = import ../../machines/vpsadminos/tank.nix pkgs;

    testScript = ''
      require 'json'
      require 'shellwords'

      machine.start
      machine.wait_for_osctl_pool('tank')
      machine.wait_until_online
      ct = get_container_id
      machine.all_succeed(
        'ip address add 198.51.100.1/32 dev lo',
        'ip -6 address add 2001:db8:618::1/128 dev lo',
        'ip -6 address add fd00:618::1/64 dev lxcbr0',
        "osctl ct new --distribution arch #{ct}",
        "osctl ct unset start-menu #{ct}",
        "osctl ct netif new bridge --link lxcbr0 --no-dhcp --gateway-v4 192.168.1.1 --gateway-v6 fd00:618::1 #{ct} eth0",
        "osctl ct netif ip add #{ct} eth0 192.168.1.70/24",
        "osctl ct netif ip add #{ct} eth0 fd00:618::70/64",
        "osctl ct start #{ct}",
      )
      machine.wait_until_succeeds("osctl ct exec #{ct} true")
      machine.all_succeed(
        "osctl ct exec #{ct} systemctl is-system-running --wait",
        "osctl ct exec #{ct} systemctl is-active systemd-networkd.service",
        "osctl ct exec #{ct} grep -Fx Gateway=192.168.1.1 /etc/systemd/network/eth0.network",
        "osctl ct exec #{ct} grep -Fx Gateway=fd00:618::1 /etc/systemd/network/eth0.network",
        "osctl ct exec #{ct} ip -4 route show default | grep -F 'via 192.168.1.1 dev eth0'",
        "osctl ct exec #{ct} ip -6 route show default | grep -F 'via fd00:618::1 dev eth0'",
        "osctl ct exec #{ct} ping -c 1 198.51.100.1",
        "osctl ct exec #{ct} ping -6 -c 1 2001:db8:618::1",
        'ping -c 1 192.168.1.70',
        "osctl ct del -f --prune #{ct}",
      )

      # The gateway options are documented as "use when DHCP is disabled".
      # With DHCP enabled, a manually added static address must not make the
      # backend render a static Gateway=, which would add a second default
      # route beside the DHCP-provided one.
      ct_dhcp = get_container_id
      machine.all_succeed(
        "osctl ct new --distribution arch #{ct_dhcp}",
        "osctl ct unset start-menu #{ct_dhcp}",
        "osctl ct netif new bridge --link lxcbr0 #{ct_dhcp} eth0",
        "osctl ct netif ip add #{ct_dhcp} eth0 192.168.1.71/24",
        "osctl ct netif ip add #{ct_dhcp} eth0 fd00:618::71/64",
        "osctl ct start #{ct_dhcp}",
      )
      begin
        machine.wait_until_succeeds("osctl ct exec #{ct_dhcp} systemctl is-system-running --wait")
      rescue StandardError => readiness_error
        begin
          [
            "osctl ct show #{ct_dhcp}",
            "osctl ct exec #{ct_dhcp} cat /etc/os-release",
            "osctl ct exec #{ct_dhcp} systemctl --failed --no-pager",
            "osctl ct exec #{ct_dhcp} systemctl list-jobs --no-pager",
            "osctl ct exec #{ct_dhcp} systemctl status systemd-networkd.service --no-pager --full --lines=40",
            "osctl ct exec #{ct_dhcp} cat /etc/systemd/network/eth0.network",
            "osctl ct exec #{ct_dhcp} bash -c #{Shellwords.escape(<<~'JOURNAL')}",
              set -o pipefail
              journalctl -b -p err --no-pager -o short-iso-precise | head -n 80
              printf 'boot error journal status: %s\n' "$?"
              units=$(systemctl --failed --plain --no-legend --no-pager)
              printf 'failed-unit query status: %s\n' "$?"
              printf '%s\n' "$units" | head -n 4 |
                while read -r unit rest; do
                  test -n "$unit" || continue
                  printf '\n--- first journal entries for failed unit %s ---\n' "$unit"
                  journalctl -b -u "$unit" --no-pager -o short-iso-precise | head -n 60
                  printf 'unit journal status: %s\n' "$?"
                done
            JOURNAL
          ].each do |diagnostic|
            begin
              bounded = "timeout -k 2 10 #{diagnostic} 2>&1 | head -c 32768"
              status, output = machine.execute("bash -o pipefail -c #{Shellwords.escape(bounded)}", timeout: 15)
              warn "DHCP guest #{ct_dhcp} readiness diagnostic (#{status}, max 32768 bytes): #{diagnostic}\n#{output}"
            rescue StandardError => diagnostic_error
              warn "DHCP guest #{ct_dhcp} readiness diagnostic unavailable: #{diagnostic}: #{diagnostic_error.class}: #{diagnostic_error.message}"
            end
          end
        ensure
          raise readiness_error
        end
      end
      machine.all_succeed(
        "osctl ct exec #{ct_dhcp} systemctl is-active systemd-networkd.service",
        "osctl ct exec #{ct_dhcp} grep -Fx DHCP=true /etc/systemd/network/eth0.network",
        "osctl ct exec #{ct_dhcp} grep -Fx Address=192.168.1.71/24 /etc/systemd/network/eth0.network",
        "osctl ct exec #{ct_dhcp} grep -Fx Address=fd00:618::71/64 /etc/systemd/network/eth0.network",
        "osctl ct exec #{ct_dhcp} ip -4 addr show dev eth0 | grep -F 192.168.1.71/24",
        "osctl ct exec #{ct_dhcp} ip -6 addr show dev eth0 | grep -F fd00:618::71/64",
      )
      machine.fails(
        "osctl ct exec #{ct_dhcp} grep -F 'Gateway=' /etc/systemd/network/eth0.network"
      )
      machine.wait_until_succeeds("osctl ct exec #{ct_dhcp} ip -4 route show default | grep -F 'dev eth0'")
      machine.succeeds('ping -c 1 192.168.1.71')

      # Renew the actual lease without restarting networkd. A successful
      # request alone is not proof: wait for a new DHCPACK lease timestamp.
      pid_query = "osctl ct exec #{ct_dhcp} systemctl show -p MainPID --value systemd-networkd.service"
      lease_query = "osctl ct exec #{ct_dhcp} networkctl --json=short status eth0"
      networkd_pid = machine.succeeds(pid_query)[1].strip.to_i
      expect(networkd_pid).to be > 0
      lease_before = JSON.parse(machine.succeeds(lease_query)[1]).fetch('DHCPv4Client').fetch('Lease').fetch('LeaseTimestampUSec')
      expect(lease_before).to be > 0
      machine.succeeds("osctl ct exec #{ct_dhcp} networkctl renew eth0")
      renewal_deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 60
      loop do
        lease_after = JSON.parse(machine.succeeds(lease_query, timeout: 10)[1]).fetch('DHCPv4Client').fetch('Lease').fetch('LeaseTimestampUSec')
        break if lease_after > lease_before
        raise 'DHCP lease did not renew without a service restart' if Process.clock_gettime(Process::CLOCK_MONOTONIC) >= renewal_deadline
        sleep(1)
      end
      expect(machine.succeeds(pid_query)[1].strip.to_i).to eq(networkd_pid)
      machine.all_succeed(
        "osctl ct exec #{ct_dhcp} ip -4 addr show dev eth0 | grep -F 192.168.1.71/24",
        "osctl ct exec #{ct_dhcp} ip -6 addr show dev eth0 | grep -F fd00:618::71/64",
        "osctl ct exec #{ct_dhcp} ip -4 route show default | grep -F 'dev eth0'",
        'ping -c 1 192.168.1.71',
      )
      machine.fails("osctl ct exec #{ct_dhcp} grep -F 'Gateway=' /etc/systemd/network/eth0.network")

      # Reconfigure the running interface: the addresses must converge through
      # a live reconfiguration and a networkd restart (DHCP renewal included)
      # without a static Gateway= reappearing.
      machine.all_succeed(
        "osctl ct netif ip add #{ct_dhcp} eth0 192.168.1.72/24",
        "osctl ct netif ip del #{ct_dhcp} eth0 192.168.1.71/24",
      )
      machine.succeeds("osctl ct exec #{ct_dhcp} systemctl restart systemd-networkd")
      machine.wait_until_succeeds("osctl ct exec #{ct_dhcp} ip -4 addr show dev eth0 | grep -F 192.168.1.72/24")
      machine.all_succeed(
        "osctl ct exec #{ct_dhcp} grep -Fx Address=192.168.1.72/24 /etc/systemd/network/eth0.network",
        "osctl ct exec #{ct_dhcp} ip -4 route show default | grep -F 'dev eth0'",
      )
      machine.fails(
        "osctl ct exec #{ct_dhcp} grep -F 'Gateway=' /etc/systemd/network/eth0.network"
      )
      machine.fails(
        "osctl ct exec #{ct_dhcp} ip -4 addr show dev eth0 | grep -F 192.168.1.71/24"
      )
      machine.succeeds("osctl ct del -f --prune #{ct_dhcp}")
    '';
  }
)
