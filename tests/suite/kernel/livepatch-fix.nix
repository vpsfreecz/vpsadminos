import ../../make-template.nix (
  { row }:
  let
    planPath = builtins.getEnv "VPSADMINOS_LIVEPATCH_PLAN";
    capturePath = builtins.getEnv "VPSADMINOS_LIVEPATCH_CAPTURE";
    qualification = import ../../lib/livepatch-context.nix {
      planJson = builtins.readFile planPath;
      captureJson = builtins.readFile capturePath;
      rowId = row.rowId;
    };
    set = qualification.planSet;
    selected = builtins.filter (oracle: builtins.elem oracle.id row.oracleIds) set.oracles;
  in
  assert planPath != "";
  assert capturePath != "";
  assert row == qualification.row;
  assert builtins.length selected == builtins.length row.oracleIds;
  {
    instance = row.rowId;

    test =
      { pkgs }:
      let
        lib = pkgs.lib;
        rubyJson = import ./livepatch-ruby-json.nix { inherit lib; };
        repositoryRoot = ../../..;
        adapters = map (
          oracle:
          let
            adapterPath = repositoryRoot + "/${oracle.testAdapter}";
            adapter = import adapterPath {
              inherit oracle pkgs qualification;
            };
          in
          assert lib.hasPrefix "os/livepatches/batches/" oracle.testAdapter;
          assert lib.hasInfix "/qualification/helpers/" oracle.testAdapter;
          assert lib.hasSuffix ".nix" oracle.testAdapter;
          assert builtins.isList (adapter.modules or [ ]);
          assert builtins.isAttrs (adapter.oracleScripts or null);
          assert builtins.hasAttr oracle.role adapter.oracleScripts;
          assert builtins.isString adapter.oracleScripts.${oracle.role};
          assert builtins.isAttrs (adapter.extraMachines or { });
          assert !((adapter.extraMachines or { }) ? machine);
          assert !(adapter ? targetNetworks) || builtins.isList adapter.targetNetworks;
          {
            inherit oracle;
            modules = adapter.modules or [ ];
            script = adapter.oracleScripts.${oracle.role};
            extraMachines = adapter.extraMachines or { };
          }
          // lib.optionalAttrs (adapter ? targetNetworks) {
            inherit (adapter) targetNetworks;
          }
        ) selected;
        oracleScripts = builtins.listToAttrs (
          map (adapter: {
            name = adapter.oracle.id;
            value = adapter.script;
          }) adapters
        );
        extraMachines = lib.foldl' (
          machines: adapter:
          assert builtins.attrNames (builtins.intersectAttrs machines adapter.extraMachines) == [ ];
          machines // adapter.extraMachines
        ) { } adapters;
        networkAdapters = builtins.filter (adapter: adapter ? targetNetworks) adapters;
        target = import ../../machines/vpsadminos/with-empty.nix {
          inherit pkgs;
          config = {
            _module.args.livepatchQualificationExact = true;
            imports = [
              ../../configs/vpsadminos/livepatch.nix
            ]
            ++ lib.concatMap (adapter: adapter.modules) adapters;
          };
        };
      in
      assert builtins.length networkAdapters <= 1;
      {
        name = "kernel-livepatch-fix-${row.rowId}";
        description = "Declared livepatch fix oracle ${row.profileId}";
        tags = [ row.runnerClass ];
        labels = {
          livepatch-profile = row.profileId;
          livepatch-set = row.setId;
        };

        testScript = ''
          require 'json'

          ROW = ${rubyJson row}
          ${import ../../lib/livepatch-context-ruby.nix { inherit qualification rubyJson; }}
          ORACLE_SCRIPTS = ${rubyJson oracleScripts}

          before(:suite) do
            machine.start
            machine.wait_until_online
            @qualification = qualification_context
            ${lib.optionalString (set.kernelVersion == "6.12.48") (
              (import ../../configs/vpsadminos/livepatch-eligibility.nix { inherit lib; }).suiteCheck
                qualification
            )}
          end

          describe 'declared fix-local oracle', order: :defined do
            it 'runs only the exact selected oracle shard' do
              expect(ORACLE_SCRIPTS.keys.sort).to eq(ROW.fetch('oracleIds').sort)
              ROW.fetch('oracleIds').each do |oracle_id|
                instance_eval(ORACLE_SCRIPTS.fetch(oracle_id), "oracle #{oracle_id}")
              end
            end
          end
        '';
      }
      // (
        if extraMachines == { } && networkAdapters == [ ] then
          { machine = target; }
        else
          {
            machines = {
              machine =
                target
                // lib.optionalAttrs (networkAdapters != [ ]) {
                  networks = (builtins.head networkAdapters).targetNetworks;
                };
            }
            // extraMachines;
          }
      );
  }
)
