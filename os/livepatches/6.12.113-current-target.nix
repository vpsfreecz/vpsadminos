{ target, context }:

let
  inputs = if builtins.isAttrs context then context else { };
  packageSource = inputs.packageSource or null;
  source = if builtins.isAttrs packageSource then packageSource else { };
  kernel = inputs.kernel or { };
  toolchain = inputs.toolchain or { };
  sameIdentity =
    builtins.isAttrs kernel
    && builtins.isAttrs toolchain
    && kernel ? outPath
    && toolchain ? outPath
    && toString kernel == (target.identity.kernelOut or null)
    && toString (kernel.dev or "") == (target.identity.kernelDev or null)
    && toString (kernel.src or "") == (target.identity.kernelSource or null)
    && toString (kernel.configfile or "") == (target.identity.configFile or null)
    && toString toolchain == (target.identity.toolchain or null)
    &&
      (if (inputs.zfsBuiltinPkg or null) == null then "absent" else toString inputs.zfsBuiltinPkg)
      == (target.identity.zfsBuiltin or null);
  current =
    sameIdentity
    && (source.revision or null) == "3fdd4fc17f987c7eff63ee7f0bc376e8eb90e495"
    && (source.narHash or null) == "sha256-xcFPCx9jwVrzyrPS6SuFmnaHUbNlw9C5qQWEfx/ksBg="
    && (source.sourcePath or null) != null
    && (source.actualPath or null) != null
    && toString source.sourcePath == toString source.actualPath
    && (source.normalCompiler or null) != null
    && target.kernelVersion == "6.12.113"
    && target.vermagic == "6.12.113 SMP preempt mod_unload modversions"
    && (kernel.modDirVersion or null) == target.kernelVersion
    && (kernel.stdenv.hostPlatform.system or null) == "x86_64-linux"
    && (kernel.stdenv.hostPlatform.linuxArch or null) == "x86_64"
    &&
      (kernel.src.urls or null) == [
        "https://github.com/vpsfreecz/linux/archive/1dfea587406b7dd79973831d1677fb2418e5e9aa.tar.gz"
      ]
    && (kernel.src.hash or null) == "sha256-IvyBosmZkpWxAK4Bz0sQ+RBwUQZwN+GtBxwjBY1lAdQ="
    && (kernel.src.outputHashMode or null) == "flat"
    && (toolchain.isGNU or false)
    && (toolchain.version or null) == "16.2.0"
    && toString toolchain == toString source.normalCompiler
    && toString (kernel.stdenv.cc or "") == toString source.normalCompiler;
in
current
