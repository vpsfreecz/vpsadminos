import ../../make-test.nix (
  { pkgs, distributions }:
  {
    name = "dist-config-nonsystemd-rundir";
    schedulingCost = 5;

    description = ''
      Test presence or absence of /run before the container's init is started
    '';

    tags = [ "ci" ];

    testScriptJobs = 5;

    machine = import ../../machines/vpsadminos/tank.nix pkgs;

    testScripts = builtins.listToAttrs (
      map (
        { distribution, version }:
        {
          name = "${distribution}-${version}";
          value = {
            description =
              if distribution == "alpine" || distribution == "chimera" then
                ''
                  Test that containers with ${distribution}-${version} have /run pre-mounted
                  before the init is started as configured
                  in osctld/configs/lxc/${distribution}/common.conf.
                ''
              else
                ''
                  Test that containers with ${distribution}-${version} do not have /run
                  pre-mounted before the init is started.
                '';

            script =
              let
                runScript = pkgs.writeScript "dist-config-nonsystemd-rundir-script.sh" ''
                  #!/bin/sh
                  fail() {
                    echo $@
                    exit 1
                  }

                  if [ "${distribution}" = "alpine" ] || [ "${distribution}" = "chimera" ]; then
                    grep -q /run /proc/mounts || fail "/run not found in /proc/mounts"
                  else
                    grep -q /run /proc/mounts && fail "/run found in /proc/mounts"
                  fi

                  exit 0
                '';
              in
              ''
                  machine.wait_for_osctl_pool("tank")
                  machine.wait_until_online

                  testct = get_container_id

                  machine.succeeds(
                    "osctl ct new --distribution ${distribution} --version ${version} #{testct}",
                  )
                  run_script_path = "/tmp/#{testct}-test-script.sh"

                  machine.push_file("${runScript}", run_script_path)
                  machine.succeeds("osctl ct runscript -r #{testct} #{run_script_path}")
                  machine.all_succeed(
                  "osctl ct del -f --prune #{testct}",
                  "osctl repository images prune"
                )
              '';
          };
        }
      ) distributions
    );
  }
)
