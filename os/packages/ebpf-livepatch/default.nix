{
  pkgs,
  lib,
  stdenv,
  kernel,
  kernelBuildPkgs ?
    kernel.kernelBuild.pkgs
      or (throw "eBPF compilation requires the selected kernel build package set"),
  bpftool ? kernelBuildPkgs.bpftools,
  libbpf ? pkgs.libbpf,
  elfutils ? pkgs.elfutils,
  zlib ? pkgs.zlib,
  programs ? {
    override_uname = {
      linkFields = [
        "uname_fentry"
        "uname_fexit"
      ];
    };
    lsm_example = {
      linkFields = [
        "lsm_cred_prep"
        "lsm_task_prctl"
        "lsm_sysctl"
      ];
    };
  },
}:

let
  kernelStdenv = kernelBuildPkgs.stdenv;
  kernelLibbpf = kernelBuildPkgs.libbpf;
  clang = kernelBuildPkgs.clang;

  progNames = builtins.attrNames programs;
  programConfigs = lib.mapAttrs (
    name: program:
    program
    // {
      linkFields = program.linkFields or [ name ];
    }
  ) programs;

  # Generate vmlinux.h from kernel BTF
  vmlinux_h = kernelStdenv.mkDerivation {
    name = "ebpf-vmlinux-h-${kernel.modDirVersion}";
    nativeBuildInputs = [ bpftool ];
    buildCommand = ''
      mkdir -p $out/include
      ${bpftool}/bin/bpftool btf dump file ${kernel.dev}/vmlinux format c > $out/include/vmlinux.h
    '';
  };

  # Compile a single BPF program to .bpf.o
  compileBpf =
    name:
    kernelStdenv.mkDerivation {
      name = "ebpf-${name}-bpf-o-${kernel.modDirVersion}";
      source = import ../../livepatches/ebpf/source.nix name;
      dontUnpack = true;

      hardeningDisable = [ "all" ];
      nativeBuildInputs = [ clang ];

      buildPhase = ''
        mkdir -p out
        cp "$source" ${name}.bpf.c

        ${clang}/bin/clang -g -O2 -target bpf \
          -D__TARGET_ARCH_x86 \
          -I${vmlinux_h}/include \
          -I${lib.getDev kernelLibbpf}/include \
          -I${kernel.dev}/include \
          -I${kernel.dev}/arch/x86/include \
          -I${kernel.dev}/arch/x86/include/generated \
          -I${kernel.dev}/arch/x86/include/generated/uapi \
          -I${kernel.dev}/arch/x86/include/uapi \
          -I${kernel.dev}/include/uapi \
          -c ${name}.bpf.c \
          -o out/${name}.bpf.o
      '';

      installPhase = ''
        mkdir -p $out
        cp out/${name}.bpf.o $out/
      '';
    };

  # Generate skeleton header from .bpf.o
  genSkel =
    name: bpfObj:
    kernelStdenv.mkDerivation {
      name = "ebpf-${name}-skel-${kernel.modDirVersion}";
      nativeBuildInputs = [ bpftool ];
      buildCommand = ''
        mkdir -p $out
        ${bpftool}/bin/bpftool gen skeleton ${bpfObj}/${name}.bpf.o > $out/${name}.skel.h
      '';
    };

  bpfObjs = lib.genAttrs progNames compileBpf;
  skelHeaders = lib.mapAttrs genSkel bpfObjs;

  # Build the loader binary
  loader = stdenv.mkDerivation {
    name = "ebpf-livepatch-loader-${kernel.modDirVersion}";
    src = ./.;

    buildInputs = [
      libbpf
      elfutils
      zlib
    ];

    buildPhase =
      let
        skelIncludes = lib.concatMapStrings (name: ''
          cp ${skelHeaders.${name}}/${name}.skel.h .
        '') progNames;
        pinLinkCalls =
          name:
          lib.concatMapStrings (linkField: ''
            err = pin_link(skel->links.${linkField}, pin_dir, "${name}", "${linkField}");
            if (err != 0) {
              goto out;
            }
          '') programConfigs.${name}.linkFields;
        programLoaders = lib.concatMapStrings (name: ''
          cat >> enabled_programs.h <<'PROGRAM_LOADER_${name}'
          #include "${name}.skel.h"

          static int load_and_attach_${name}(void)
          {
            struct ${name}_bpf *skel;
            int err;

            skel = ${name}_bpf__open_and_load();
            if (!skel) {
              fprintf(stderr, "ebpf-livepatch: failed to open/load ${name}\n");
              return -1;
            }

            err = ${name}_bpf__attach(skel);
            if (err < 0) {
              fprintf(stderr, "ebpf-livepatch: failed to attach ${name}: %d\n", err);
              ${name}_bpf__destroy(skel);
              return -1;
            }

            fprintf(stderr, "ebpf-livepatch: ${name} loaded and attached\n");
            return 0;
          }

          static int pin_${name}(const char *pin_dir)
          {
            struct ${name}_bpf *skel;
            int err;

            skel = ${name}_bpf__open_and_load();
            if (!skel) {
              fprintf(stderr, "ebpf-livepatch: failed to open/load ${name}\n");
              return -1;
            }

            err = ${name}_bpf__attach(skel);
            if (err < 0) {
              fprintf(stderr, "ebpf-livepatch: failed to attach ${name}: %d\n", err);
              ${name}_bpf__destroy(skel);
              return -1;
            }

          ${pinLinkCalls name}
            fprintf(stderr, "ebpf-livepatch: ${name} pinned in %s\n", pin_dir);

          out:
            ${name}_bpf__destroy(skel);
            return err == 0 ? 0 : -1;
          }
          PROGRAM_LOADER_${name}
        '') progNames;
        programTableEntries = lib.concatMapStrings (name: ''
          { "${name}", load_and_attach_${name}, pin_${name} },
        '') progNames;
      in
      ''
        runHook preBuild

        # Copy skeleton headers
        ${skelIncludes}

        # Generate skeleton-specific loader glue from the Nix program set.
        cat > enabled_programs.h <<'PROGRAMS_HEADER'
        /* Generated by os/packages/ebpf-livepatch/default.nix. */
        PROGRAMS_HEADER
        ${programLoaders}
        cat >> enabled_programs.h <<'PROGRAMS_TABLE'
        static const struct ebpf_program ebpf_programs[] = {
        ${programTableEntries}
        };
        static const size_t ebpf_program_count =
          sizeof(ebpf_programs) / sizeof(ebpf_programs[0]);
        PROGRAMS_TABLE

        # Compile the loader
        ${stdenv.cc}/bin/${stdenv.cc.targetPrefix}cc -g -O2 -Wall \
          -I${lib.getDev libbpf}/include \
          -c loader.c \
          -o loader.o

        ${stdenv.cc}/bin/${stdenv.cc.targetPrefix}cc loader.o \
          -L${libbpf}/lib \
          -lbpf -lelf -lz \
          -o ebpf-loader

        runHook postBuild
      '';

    installPhase = ''
      mkdir -p $out/bin $out/bpf
      cp ebpf-loader $out/bin/
    ''
    + lib.concatMapStrings (name: ''
      cp ${bpfObjs.${name}}/${name}.bpf.o $out/bpf/
    '') progNames
    + "";

    meta.description = "eBPF livepatch loader for vpsAdminOS";
  };

in
{
  inherit vmlinux_h bpfObjs loader;
}
