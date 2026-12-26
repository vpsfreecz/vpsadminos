{ lib }:

let
  version = "6.12.48";
  nativeStore = "/nix/store/gap5n5958l15bhvqai7rd9axmrxlyh25-linux-6.12.48";
  contract = {
    inherit version;
    build = 1;
    target = "configured-6-12-48-6847b258af51";
    image = "${nativeStore}/bzImage";
    imageSha256 = "f2b8933b787d0e3dc5e45589e7b727a5c7f93dcf298d30ed718353840dd90d80";
    notesSha256 = "9eaee5ea5e5544e6132fa275cdb07ebdb072cbef6755b11ec50c8ed71b0800ba";
    configSha256 = "17d9f022289d2d38b1436eb06195bc0f48e5417c429b459165a5dea656b979eb";
    modules = {
      "kernel/fs/nfsd/nfsd.ko.xz" = "1d0037a802b50360971708317573c698058d8e9b061166a773331a123262e4fc";
      "kernel/net/sunrpc/auth_gss/auth_rpcgss.ko.xz" =
        "b93a202ff5574b5573b70dfb95c3056a835180d4e022f087b37c97993af2db13";
      "kernel/net/sunrpc/sunrpc.ko.xz" =
        "f21e3ac377dc3987732705d1ff06dd435477864ff44cf6dacdd1fc3ad145778b";
    };
    nativeModuleTree = "${nativeStore}/lib/modules/${version}";
  };
  binding =
    {
      planSet,
      capturedSet,
      bindings,
      row ? null,
      platform ? null,
    }:
    bindings
    // {
      set = planSet.id;
      kernel = planSet.kernelVersion;
      build = planSet.targetRequirements.kernelBuildRevision;
      inherit row platform;
      releases = map (member: member.release) planSet.members;
      members = map (member: {
        inherit (member) release;
        inherit (member.identity)
          sourceRevision
          targetId
          producer
          module
          moduleName
          moduleSha256
          ;
      }) capturedSet.members;
    };
  digest = input: builtins.hashString "sha256" (builtins.toJSON (binding input));
  forQualification = qualification: {
    inherit (qualification) planSet capturedSet bindings;
    row = qualification.row.rowId;
    platform = qualification.row.platform.id;
  };
in
{
  inherit version digest;
  qualificationInput = forQualification;
  suiteCheck = qualification: ''
    machine.succeeds('/etc/livepatch-eligibility/verify ${digest (forQualification qualification)}')
  '';
  make =
    {
      pkgs,
      input,
      sourceRevision,
      kernelImage,
      kernelBuild,
      planFile,
      captureFile,
      ordinaryCrashDump ? false,
      test ? null,
    }:
    assert builtins.isBool ordinaryCrashDump;
    assert !ordinaryCrashDump || ((input.row or null) == null && (input.platform or null) == null);
    let
      root = if test == null then "" else test.root;
      receipt = "/run/livepatch-eligibility/receipt.json";
      bindingFile = pkgs.writeText "livepatch-eligibility-binding.json" (builtins.toJSON (binding input));
      options = {
        inherit
          root
          receipt
          kernelImage
          kernelBuild
          planFile
          captureFile
          sourceRevision
          bindingFile
          ordinaryCrashDump
          ;
        lockSha256 =
          if test == null then builtins.hashFile "sha256" ../../../flake.lock else test.lockSha256;
        modinfo = if test == null then "${pkgs.kmod}/bin/modinfo" else test.modinfo;
        lscpu = if test == null then "${pkgs.util-linux}/bin/lscpu" else test.lscpu;
        bindingSha256 = digest input;
        contract = if test == null then contract else contract // test.contract;
      };
      optionsFile = pkgs.writeText "livepatch-eligibility-inputs.json" (builtins.toJSON options);
      reader = pkgs.writeText "livepatch-eligibility.py" (import ./livepatch-eligibility-reader.nix);
      coreutils = "${pkgs.coreutils}/bin";
      run = "${coreutils}/timeout --kill-after=2s 15s ${pkgs.python3}/bin/python3 -I ${reader} ${optionsFile}";
      stop = if test == null then "${coreutils}/sleep 3600" else test.stop;
    in
    {
      verify = pkgs.writeShellScript "livepatch-eligibility-verify" ''
        exec ${run} verify "$@"
      '';
      beforeLoad = ''
        if ${run} admit; then
          if ${run} report ${options.bindingSha256}; then
            eligibility_status=0
          else
            eligibility_status=$?
          fi
        else
          eligibility_status=$?
        fi
        if test "$eligibility_status" -ne 0; then
          ${coreutils}/rm -f -- ${lib.escapeShellArg (root + receipt)} || :
          if test "$eligibility_status" -ne 42; then
            eligibility_boot=unknown
            if IFS= read -r eligibility_id < ${
              lib.escapeShellArg (root + "/proc/sys/kernel/random/boot_id")
            }; then
              case "$eligibility_id" in
                *[!0-9a-f-]*|"") ;;
                *) if test "''${#eligibility_id}" -eq 36; then eligibility_boot=$eligibility_id; fi ;;
              esac
            fi
            eligibility_payload=$(printf '{"binding":"%s","boot":"%s","utc":"%s","decision":"refuse","reason":"guard-exit-%d"}' \
              ${options.bindingSha256} "$eligibility_boot" "$(${coreutils}/date -u +%FT%TZ)" "$eligibility_status" |
              ${coreutils}/base64 -w0) || :
            printf 'LIVEPATCH-ELIGIBILITY-V1 %s\n' "$eligibility_payload" || :
          fi
          echo 'Livepatch eligibility check refused this boot before loading; see the eligibility receipt in the machine log.' >&2 || :
          while :; do
            ${stop} || :
          done
        fi
      '';
    };
}
