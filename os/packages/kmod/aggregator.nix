# Adapted from nixpkgs 3fdd4fc17f987c7eff63ee7f0bc376e8eb90e495,
# pkgs/os-specific/linux/kmod/aggregator.nix. Our custom kernels retain their
# existing modules_install/signature contract without kmodigest bundles.
{
  stdenvNoCC,
  kmod,
  modules,
  buildEnv,
  name ? "kernel-modules",
}:

buildEnv {
  inherit name;
  paths = modules;
  pathsToLink = [
    "/lib/modules"
    "/etc/depmod.d"
  ];

  postBuild = ''
    source ${stdenvNoCC}/setup

    if ! test -d "$out/lib/modules"; then
      echo "No modules found."
      exit 0
    fi

    kernelVersion=$(cd $out/lib/modules && ls -d *)
    if test "$(echo $kernelVersion | wc -w)" != 1; then
      echo "inconsistent kernel versions: $kernelVersion"
      exit 1
    fi

    echo "kernel version is $kernelVersion"
    shopt -s extglob

    if test -w $out/lib/modules/$kernelVersion; then
      rm -f $out/lib/modules/$kernelVersion/modules.!(builtin*|order*|cer)
      ${kmod}/bin/depmod -b $out -C $out/etc/depmod.d -a $kernelVersion
      cd -- "$out/lib/modules/$kernelVersion"

      # A symlink entry also selects the certificate format: broken inputs must
      # fail rather than be mistaken for a supported legacy module tree.
      if test -e modules.cer || test -L modules.cer; then
        cp --no-preserve=mode,ownership --remove-destination \
          -- "$(readlink -f modules.cer)" modules.cer
        sed "1,$(wc -l < modules.order)d; s/\.ko.*/.ko.cer/" modules.dep \
          | xargs -d'\n' cat >> modules.cer
      else
        # Follow joined directory links and include dangling sidecar entries.
        # Only wholly certificate-free inputs have the legacy depmod-only form.
        sidecar=$(find -L . -name '*.ko.cer' -print -quit)
        if test -n "$sidecar"; then
          echo "Kernel module certificate $sidecar exists without modules.cer" >&2
          exit 1
        fi
      fi
    fi
  '';
}
