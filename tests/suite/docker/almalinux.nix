import ./base.nix {
  schedulingCost = 20;
  distribution = "almalinux";
  tests = [
    {
      version = "8";
      setup = ''
        machine.all_succeed(
          "osctl ct exec #{ct} yum update -y",
          "osctl ct exec #{ct} yum install -y yum-utils",
          "osctl ct exec #{ct} yum-config-manager --add-repo https://download.docker.com/linux/centos/docker-ce.repo",
          "osctl ct exec #{ct} yum install -y docker-ce docker-ce-cli containerd.io",
        )

        configure_docker_registry_mirrors(ct)
        configure_docker_iptables_nft(ct)
        restart_docker(ct)
      '';
    }
    {
      version = "9";
      setup = ''
        machine.all_succeed(
          "osctl ct exec #{ct} yum update -y",
          "osctl ct exec #{ct} yum install -y yum-utils",
          "osctl ct exec #{ct} yum-config-manager --add-repo https://download.docker.com/linux/centos/docker-ce.repo",
          "osctl ct exec #{ct} yum install -y docker-ce docker-ce-cli containerd.io",
        )

        configure_docker_registry_mirrors(ct)
        configure_docker_iptables_nft(ct)
        restart_docker(ct)
      '';
    }
    {
      version = "10";
      setup = ''
        machine.all_succeed(
          "osctl ct exec #{ct} yum update -y",
          "osctl ct exec #{ct} yum install -y yum-utils",
          "osctl ct exec #{ct} yum-config-manager --add-repo https://download.docker.com/linux/centos/docker-ce.repo",
          "osctl ct exec #{ct} yum install -y docker-ce docker-ce-cli containerd.io",
        )

        configure_docker_registry_mirrors(ct)
        configure_docker_iptables_nft(ct)
        restart_docker(ct)
      '';
    }
  ];
}
