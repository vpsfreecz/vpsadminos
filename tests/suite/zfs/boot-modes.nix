import ../../make-test.nix (
  { pkgs }:
  let
    guestConfig =
      zfsBuiltin:
      { config, pkgs, ... }:
      {
        boot.zfsBuiltin = zfsBuiltin;
        environment.systemPackages = with pkgs; [
          kmod
          coreutils
          findutils
          gnugrep
        ];
        environment.etc = {
          "zfs-boot-mode".text = "${if config.boot.zfsBuiltin then "builtin" else "external"}\n";
          "zfs-boot-mode-module-package".text =
            let
              package =
                if config.boot.zfsBuiltin then config.boot.kernelPackage else config.boot.kernelPackages.zfs;
            in
            "${package}\n";
          "zfs-boot-mode-kernel-release".text = "${config.boot.kernelPackage.modDirVersion}\n";
          "zfs-boot-mode-kernel-source".text = ''
            ${config.boot.kernelVersion}
            ${config.boot.kernelBuild.definition.rev}
          '';
          "zfs-boot-mode-kernel-config".source = config.boot.kernelPackage.configfile;
        };
      };
  in
  {
    name = "zfs-boot-modes";
    schedulingCost = 1;
    description = "Default-kernel ZFS boot and data operations with source-integrated and external providers";
    tags = [ "ci" ];

    # Keep normal kernel selection in both configurations. Metadata parity is
    # checked separately; these guests exercise the resulting boot artifacts.
    machines = {
      builtin_zfs = import ../../machines/vpsadminos/with-tank.nix {
        inherit pkgs;
        config = guestConfig true;
      };
      external_zfs = import ../../machines/vpsadminos/with-tank.nix {
        inherit pkgs;
        config = guestConfig false;
      };
    };

    testScript = import ../../lib/stable-kernel-livepatch-ruby.nix + ''
      describe 'default-kernel ZFS packaging' do
        { builtin: builtin_zfs, external: external_zfs }.each do |mode, host|
          it "boots and preserves data through ZFS operations with the #{mode} ZFS package" do
            host.start
            host.wait_for_osctl_pool('tank')
            base_release = host.succeeds('cat /etc/zfs-boot-mode-kernel-release')[1].strip
            kernel_version, linux_revision = host.succeeds('cat /etc/zfs-boot-mode-kernel-source')[1].lines(chomp: true)
            expect(linux_revision).to match(/\A[0-9a-f]{40}\z/)

            # Use the booted generation, not a possibly switched userspace.
            evidence = JSON.parse(host.succeeds('cat /run/booted-system/etc/vpsadminos/security-evidence.json')[1])
            expect(evidence).to be_a(Hash)
            expect(evidence.fetch('schemaVersion')).to eql(1)
            expect(evidence.fetch('kernelVersion')).to eq(kernel_version)
            expect(evidence.fetch('kernelModDirVersion')).to eq(base_release)
            expect(evidence.fetch('kernelSourceRevision')).to eq(linux_revision)
            kernel_state = assert_stable_kernel_livepatch(host, base_release)
            host.succeeds('test -d /sys/module/zfs/parameters')
            expect(host.succeeds('cat /etc/zfs-boot-mode')[1].strip).to eq(mode.to_s)
            # Check each configured provider in its actual mode; resolver
            # provenance does not identify the bytes of an already-loaded module.
            _, provenance = host.succeeds("release=#{Shellwords.escape(kernel_state.fetch(:base_release))}\n" + <<~'SH')
              set -eu
              mode=$(cat /etc/zfs-boot-mode)
              package=$(cat /etc/zfs-boot-mode-module-package)
              test "$(readlink -f -- "$package")" = "$package"
              module_dir="$package/lib/modules/$release"
              test -d "$module_dir"
              printf 'Expected module package: %s\nKernel release: %s\n' "$package" "$release"

              tmp=$(mktemp -d)
              trap 'rm -rf -- "$tmp"' EXIT
              find "$module_dir" -name 'zfs.ko*' -print > "$tmp/candidates"
              if [ "$mode" = builtin ] && grep -qx 'CONFIG_ZFS=y' /etc/zfs-boot-mode-kernel-config; then
                grep -Fx 'CONFIG_ZFS=y' /etc/zfs-boot-mode-kernel-config
                test "$(grep -c '^zfs ' /proc/modules)" -eq 0
                test ! -s "$tmp/candidates"
                grep -Eq '(^|/)zfs\.ko$' "$module_dir/modules.builtin"
                printf 'Configured kernel contains builtin ZFS; no loadable ZFS module\n'
                printf '%s\n' builtin
                exit 0
              fi
              if [ "$mode" = builtin ]; then
                # The historical source integration retains loadable ZFS in
                # the kernel output, rather than a separate provider package.
                grep -Fx 'CONFIG_ZFS=m' /etc/zfs-boot-mode-kernel-config
              else
                test "$mode" = external
                test "$(grep -c '^CONFIG_ZFS=y$' /etc/zfs-boot-mode-kernel-config)" -eq 0
              fi
              grep -q '^zfs ' /proc/modules
              test "$(wc -l < "$tmp/candidates")" -eq 1
              IFS= read -r candidate < "$tmp/candidates"
              module=$(readlink -f -- "$candidate")
              case "$module" in
                "$package"/*) ;;
                *) printf 'Module escapes expected package: %s\n' "$module" >&2; exit 1 ;;
              esac
              test -f "$module"
              case "$(basename -- "$candidate")" in
                zfs.ko|zfs.ko.xz) ;;
                *) printf 'Unsupported module format: %s\n' "$candidate" >&2; exit 1 ;;
              esac
              selected=$(modinfo -b /run/booted-system/kernel-modules -k "$release" -n zfs)
              selected=$(readlink -f -- "$selected")
              printf 'Expected module: %s\nmodinfo module: %s\n' "$module" "$selected"
              test "$selected" = "$module"
              printf 'Configured module provider resolution matches selected output\n'
              printf '%s\n' "$selected"
            SH
            diagnostics = provenance.lines
            provider = diagnostics.pop.chomp
            puts "#{mode} ZFS provenance:\n#{diagnostics.join}"

            host.all_succeed(
              'zfs create tank/boot-mode-source',
              'printf zfs-boot-mode-payload > /tank/boot-mode-source/payload',
              'zfs snapshot tank/boot-mode-source@saved',
              'zfs clone tank/boot-mode-source@saved tank/boot-mode-clone',
              'cmp /tank/boot-mode-source/payload /tank/boot-mode-clone/payload',
              'printf changed > /tank/boot-mode-source/payload',
              'zfs rollback tank/boot-mode-source@saved',
              'zfs send tank/boot-mode-source@saved | zfs receive tank/boot-mode-received',
              'cmp /tank/boot-mode-source/payload /tank/boot-mode-received/payload',
            )
            %w[source clone received].each do |copy|
              expect(host.succeeds("cat /tank/boot-mode-#{copy}/payload")[1]).to eq('zfs-boot-mode-payload')
            end
            host.all_succeed(
              'zfs destroy tank/boot-mode-clone',
              'zfs destroy -r tank/boot-mode-received',
              'zfs destroy -r tank/boot-mode-source',
            )
            puts "#{mode} ZFS payload operations and cleanup completed"
            host.stop
            puts "ZFS boot mode=#{mode} base=#{base_release} effective=#{kernel_state.fetch(:effective_release)} " \
                 "linux=#{linux_revision} provider=#{provider}"
          end
        end
      end
    '';
  }
)
