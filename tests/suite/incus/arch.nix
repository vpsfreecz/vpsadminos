import ./base.nix {
  schedulingCost = 5;
  distribution = "arch";
  tests = [
    {
      version = "latest";
      mapBase = 1000000;
      # Temporary upstream Arch/latest incompatibility: cowsql 1.15.9 expects
      # WAL headers first, but SQLite 3.55 writes page data first. Incus
      # 7.7.0-1 aborts in cowsql's vfsWalWrite. Test unmodified Arch packages.
      # Remove this flag when upstream packages fix the incompatibility:
      # a fully successful script is unexpected and fails CI while marked.
      # https://github.com/lxc/incus/issues/4622
      # https://github.com/cowsql/cowsql/issues/51
      # https://github.com/cowsql/cowsql/pull/50
      expectFailure = true;
      setup = ''
        # Arch images include legacy iptables, but incus pulls iptables-nft,
        # so remove the conflicting package before installing incus.
        machine.succeeds(
          "osctl ct exec #{ct} sh -c 'pacman -Q iptables >/dev/null 2>&1 && pacman -Rdd --noconfirm iptables || true'",
        )
        machine.succeeds_with_retries(
          "osctl ct exec #{ct} pacman -Syu --noconfirm iptables-nft incus",
          attempts: 3,
          retry_delay: 15,
          timeout: 900,
        )
      '';
      preStart = ''
        ct_shell(
          ct,
          "incus config set i1 #{Shellwords.escape('raw.lxc=lxc.sched.core = 0')}"
        )
      '';
    }
  ];
}
