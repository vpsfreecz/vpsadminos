args:
let
  templateValues =
    if (args.templateArgs or null) != null then
      args.templateArgs
    else if (args.templateArgsInJson or null) != null then
      builtins.fromJSON args.templateArgsInJson
    else
      abort "provide templateArgs or templateArgsInJson";
  row = templateValues.row;
in
if row.managerFixture or false then
  import ./livepatch-set/manager.nix (args // { inherit row; })
else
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
      capturedSet = qualification.capturedSet;
    in
    assert planPath != "";
    assert capturePath != "";
    assert row == qualification.row;
    assert row.scope == "set";
    assert row.oracleIds == [ ];
    assert row.oracleShard == "none";
    assert row.validator == "builtin/generic-livepatch-safety-v1";
    {
      instance = row.rowId;

      test =
        { pkgs }:
        let
          lib = pkgs.lib;
          rubyJson = import ./livepatch-ruby-json.nix { inherit lib; };
          workload = import ./livepatch-set/workload.nix { inherit pkgs; };
        in
        {
          name = "kernel-livepatch-set-${row.rowId}";
          description = "Generic livepatch whole-set qualification for ${row.profileId}";
          tags = [ row.runnerClass ];
          labels = {
            livepatch-profile = row.profileId;
            livepatch-set = row.setId;
          };

          machine =
            (import ../../machines/vpsadminos/with-empty.nix {
              inherit pkgs;
              config =
                { lib, ... }:
                {
                  imports = [ ../../configs/vpsadminos/livepatch.nix ] ++ workload.modules;
                  _module.args.livepatchQualificationExact = true;
                  boot.qemu = {
                    cpus = lib.mkOverride 0 8;
                    cpu = {
                      cores = lib.mkOverride 0 8;
                      threads = lib.mkOverride 0 1;
                      sockets = lib.mkOverride 0 1;
                    };
                    memory = lib.mkOverride 0 8192;
                  };
                  environment.systemPackages = [
                    pkgs.coreutils
                    pkgs.jq
                    pkgs.kmod
                  ];
                };
            })
            // {
              shells = [ "diagnostics" ];
            };

          testScript = ''
            require 'json'
            require 'shellwords'

            ROW = ${rubyJson row}
            ${import ../../lib/livepatch-context-ruby.nix { inherit qualification rubyJson; }}
            EXPECTED_SET = ${rubyJson set}
            EXPECTED_CAPTURE = ${rubyJson capturedSet}
            WORKLOAD_DIMENSIONS = %w[
              cpu scheduler forkExec cgroupMigration loopbackNetwork
              filesystemIntegrity
            ].freeze
            KERNEL_FAULT_PATTERN = /BUG:|kernel BUG at|WARNING:|Oops:|general protection fault|[Kk]ernel panic|Invalid relocation target|disagrees about version|Unknown symbol|blocked for more than|soft lockup|hard LOCKUP|(?:rcu|RCU).*stall|livepatch.*(?:error|failed)/

            def patch_dir(module_name)
              "/sys/kernel/livepatch/#{module_name}"
            end

            def shell(value)
              Shellwords.escape(value)
            end

            # MUTATION_GENERIC_WAIT_ENABLED_BEGIN
            def wait_enabled(module_name)
              dir = shell(patch_dir(module_name))
              machine.wait_until_succeeds(
                "test -d #{dir} && test \"$(cat #{dir}/enabled)\" = 1 && " \
                  "test \"$(cat #{dir}/transition)\" = 0 && " \
                  "test \"$(cat #{dir}/replace)\" = 0",
                timeout: 180,
              )
            end

            # MUTATION_GENERIC_WAIT_ENABLED_END

            # F9_GENERIC_COMPLETED_DISABLE_BEGIN
            def wait_completed_disable(module_name)
              machine.wait_until_succeeds(
                "test ! -d #{shell(patch_dir(module_name))} && " \
                  "test -d /sys/module/#{shell(module_name)}",
                timeout: 180,
              )
            end
            # F9_GENERIC_COMPLETED_DISABLE_END

            # F9_GENERIC_REMOVAL_WAIT_BEGIN
            def wait_removed(module_name)
              machine.wait_until_succeeds(
                "test ! -d #{shell(patch_dir(module_name))} && " \
                  "test ! -d /sys/module/#{shell(module_name)}",
                timeout: 180,
              )
            end
            # F9_GENERIC_REMOVAL_WAIT_END


            def validate_capture
              expect(@set).to eq(EXPECTED_SET)
              expect(@captured_set).to eq(EXPECTED_CAPTURE)
              expect(ROW.fetch('oracleIds')).to eq([])
              expect(ROW.fetch('oracleShard')).to eq('none')
              expect(ROW.fetch('validator')).to eq('builtin/generic-livepatch-safety-v1')

              @captured_set.fetch('members').each do |member|
                identity = member.fetch('identity')
                producer = shell(identity.fetch('producer'))
                module_path = shell(identity.fetch('module'))
                evidence = "#{producer}/share/vpsadminos-livepatch"
                machine.all_succeed(
                  "test -f #{module_path}",
                  "test \"$(sha256sum #{module_path} | cut -d' ' -f1)\" = #{identity.fetch('moduleSha256')}",
                  "test \"$(sha256sum #{evidence}/manifest.json | cut -d' ' -f1)\" = #{identity.fetch('manifestSha256')}",
                  "test \"$(sha256sum #{evidence}/inspection.json | cut -d' ' -f1)\" = #{identity.fetch('inspectionSha256')}",
                  "test \"$(sha256sum #{evidence}/closure.json | cut -d' ' -f1)\" = #{identity.fetch('closureSha256')}",
                  "jq -e '.matches == true and .mismatches == {}' #{evidence}/closure.json",
                  "jq -e --arg name #{shell(identity.fetch('moduleName'))} '.module.name == $name and .buildInvocation.nonReplaceRequested == true' #{evidence}/inspection.json",
                )
              end
            end

            def admit_platform
              expected_vendor = {
                'amd' => 'AuthenticAMD',
                'intel' => 'GenuineIntel',
              }.fetch(ROW.fetch('platform').fetch('id'))
              architecture = machine.succeeds('uname -m')[1].strip
              vendors = machine.succeeds(
                "awk -F: '/^vendor_id/{gsub(/[[:space:]]/, \"\", $2); print $2}' /proc/cpuinfo | LC_ALL=C sort -u",
              )[1].lines.map(&:strip).reject(&:empty?)
              hypervisor_flag = machine.succeeds(
                "awk -F: '/^flags/{found=1; if ($2 !~ /(^|[[:space:]])hypervisor([[:space:]]|$)/) missing=1} END{exit (!found || missing)}' /proc/cpuinfo && printf true",
              )[1].strip == 'true'
              lscpu = JSON.parse(machine.succeeds('LC_ALL=C lscpu --json')[1])
              facts = lscpu.fetch('lscpu').to_h do |entry|
                [entry.fetch('field').delete_suffix(':'), entry.fetch('data')]
              end
              hypervisor_vendor = facts.fetch('Hypervisor vendor')

              expect(architecture).to eq('x86_64')
              expect(facts.fetch('Architecture')).to eq('x86_64')
              expect(vendors).to eq([expected_vendor])
              expect(hypervisor_flag).to be(true)
              expect(hypervisor_vendor).to eq('KVM')
              {
                id: ROW.fetch('platform').fetch('id'),
                architecture: architecture,
                cpuVendor: expected_vendor,
                hypervisorFlag: hypervisor_flag,
                hypervisorVendor: hypervisor_vendor,
                admitted: true,
              }
            end

            def workload_snapshot
              value = JSON.parse(machine.succeeds('livepatch-generic-workload snapshot')[1])
              expect(value.keys.sort).to eq(WORKLOAD_DIMENSIONS.sort)
              expect(value.values).to all(be_a(Integer).and(be > 0))
              value
            end

            def workload_progress(baseline)
              value = JSON.parse(
                machine.succeeds(
                  "livepatch-generic-workload progress #{shell(JSON.generate(baseline))}",
                )[1],
              )
              WORKLOAD_DIMENSIONS.each do |dimension|
                expect(value.fetch(dimension)).to be > baseline.fetch(dimension)
              end
              value
            end

            # AGE1_GENERIC_AGING_BEGIN
            def monotonic_seconds
              Process.clock_gettime(Process::CLOCK_MONOTONIC)
            end

            def aging_sleep(seconds)
              sleep(seconds)
            end

            def age_workload(settings)
              required_seconds = settings.fetch('dwellSeconds')
              checkpoint_seconds = settings.fetch('checkpointSeconds')
              started_at = monotonic_seconds
              before = workload_snapshot
              checkpoints = []
              checkpoint_target = checkpoint_seconds

              while checkpoint_target <= required_seconds
                remaining = checkpoint_target - (monotonic_seconds - started_at)
                aging_sleep(remaining) if remaining.positive?
                after = workload_progress(before)
                checkpoints << {
                  elapsedSeconds: (monotonic_seconds - started_at).floor,
                  before: before,
                  after: after,
                }
                before = after
                checkpoint_target += checkpoint_seconds
              end

              if checkpoints.empty? || checkpoints.last.fetch(:elapsedSeconds) < required_seconds
                remaining = required_seconds - (monotonic_seconds - started_at)
                aging_sleep(remaining) if remaining.positive?
                after = workload_progress(before)
                checkpoints << {
                  elapsedSeconds: (monotonic_seconds - started_at).floor,
                  before: before,
                  after: after,
                }
              end

              {
                evidenceClass: settings.fetch('evidenceClass'),
                developmentDwellSeconds: settings.fetch('developmentDwellSeconds'),
                releaseDwellSeconds: settings.fetch('releaseDwellSeconds'),
                requiredSeconds: required_seconds,
                observedSeconds: (monotonic_seconds - started_at).floor,
                checkpointSeconds: checkpoint_seconds,
                checkpoints: checkpoints,
              }
            end

            def run_workload_transition(aging_settings = nil)
              machine.succeeds('livepatch-generic-workload start', timeout: 30)
              cleanup_complete = false
              primary_error = nil
              begin
                initial = workload_snapshot
                aging = aging_settings.nil? ? nil : age_workload(aging_settings)
                forward_progress = []
                reverse_progress = []
                forward = load_set(forward_progress)
                reverse = reverse_set(reverse_progress)
                final = workload_snapshot
                busy = {
                  dimensions: WORKLOAD_DIMENSIONS,
                  initial: initial,
                  forwardProgress: forward_progress,
                  reverseProgress: reverse_progress,
                  final: final,
                  cleanupComplete: false,
                }
              rescue Exception => error
                primary_error = error
                raise
              ensure
                if primary_error.is_a?(OsVm::UnrecoverableTimeoutError)
                  warn 'generic workload cleanup incomplete: command channel is unrecoverable; cleanup not attempted'
                else
                  begin
                    cleanup = JSON.parse(
                      machine.succeeds('livepatch-generic-workload cleanup', timeout: 60)[1],
                    )
                    raise 'generic workload cleanup was incomplete' unless cleanup == { 'cleanupComplete' => true }

                    cleanup_complete = true
                  rescue Exception => cleanup_error
                    raise if primary_error.nil?

                    warn "generic workload cleanup failed (#{cleanup_error.class}): #{cleanup_error.message}"
                  end
                end
              end
              busy[:cleanupComplete] = cleanup_complete
              {
                forward: forward,
                reverse: reverse,
                busy: busy,
                aging: aging,
              }
            end
            # AGE1_GENERIC_AGING_END

            # MUTATION_GENERIC_LOAD_SET_BEGIN
            def load_set(progress_log = nil)
              observations = []
              @captured_set.fetch('members').each_with_index do |member, index|
                expected_member = @set.fetch('members').fetch(index)
                identity = member.fetch('identity')
                baseline = workload_snapshot unless progress_log.nil?
                mutation_succeeds(member, 'insmod', "insmod #{shell(identity.fetch('module'))}")
                wait_enabled(identity.fetch('moduleName'))
                machine.succeeds("test \"$(uname -r)\" = #{shell(member.fetch('release'))}")
                observations << {
                  release: member.fetch('release'),
                  enabled: 1,
                  transition: 0,
                  replace: 0,
                }
                unless progress_log.nil?
                  progress_log << {
                    release: member.fetch('release'),
                    before: baseline,
                    after: workload_progress(baseline),
                  }
                end
                expect(member.fetch('release')).to eq(expected_member.fetch('release'))
              end
              observations
            end

            # MUTATION_GENERIC_LOAD_SET_END

            # F9_GENERIC_REVERSE_SET_BEGIN
            # MUTATION_GENERIC_DIAGNOSTICS_BEGIN
            def prepare_mutation_diagnostics
              machine.succeeds('true', timeout: 15, shell: :diagnostics)
              @mutation_observations = 0
              @mutation_nmi_attempted = false
            end

            def mutation_diagnostic_wait(condition, mutex, seconds)
              condition.wait(mutex, seconds)
            end

            def mutation_succeeds(member, operation, command)
              # The syscall can wait for a transition before the separate state check starts.
              timeout = 180
              return machine.succeeds(command, timeout: timeout) if @mutation_observations.nil?

              started = monotonic_seconds
              mutex = Mutex.new
              condition = ConditionVariable.new
              pending = true
              completed = nil
              diagnostic = nil
              observer = Thread.new do
                begin
                  due = mutex.synchronize do
                    while pending && (remaining = started + 30 - monotonic_seconds).positive?
                      mutation_diagnostic_wait(condition, mutex, remaining)
                    end
                    pending
                  end
                  if due
                    observed = monotonic_seconds
                    diagnostic = { operation: operation, module: member.fetch('identity').fetch('moduleName'),
                                   release: member.fetch('release'), row: ROW.fetch('rowId'),
                                   mutationStarted: started, started: observed }
                    if observed >= started + 35
                      diagnostic[:status] = 'late/missed'
                    elsif @mutation_diagnostics_unusable
                      diagnostic[:status] = 'diagnostics channel is unrecoverable; observation skipped'
                    elsif @mutation_observations >= 21
                      diagnostic[:status] = 'observation cap exhausted'
                    else
                      @mutation_observations += 1
                      nmi_backtrace = mutex.synchronize do
                        eligible = pending && operation == 'insmod' &&
                          ROW.fetch('rowId') == '6.12.48.1--set-vendor-busy-transition--intel' &&
                          !@mutation_nmi_attempted
                        @mutation_nmi_attempted = true if eligible
                        eligible
                      end
                      diagnostic[:snapshot] = VpsadminosFailureLogs.livepatch_snapshot(
                        machine, member.fetch('identity'), operation,
                        python: "${pkgs.python3}/bin/python3",
                        dmesg_start: @dmesg_start,
                        deadline: started + 45, nmi_backtrace: nmi_backtrace,
                      )
                    end
                  end
                rescue Exception => error
                  diagnostic ||= { operation: operation, mutationStarted: started }
                  diagnostic[:error] = "#{error.class}: #{error.message}"
                  @mutation_diagnostics_unusable = true if error.is_a?(OsVm::UnrecoverableTimeoutError)
                ensure
                  if diagnostic
                    diagnostic[:ended] = monotonic_seconds
                    diagnostic[:elapsed] = diagnostic[:ended] - (diagnostic[:started] || started)
                  end
                end
              end
              begin
                machine.succeeds(command, timeout: timeout)
              ensure
                mutex.synchronize do
                  completed = monotonic_seconds
                  pending = false
                  condition.broadcast
                end
                begin
                  observer.join
                  if diagnostic
                    diagnostic[:mutationCompleted] = completed
                    snapshot = diagnostic[:snapshot]
                    diagnostic[:completedDuringCollection] =
                      if snapshot && snapshot[:status].is_a?(Integer)
                        diagnostic[:started] <= completed && completed <= diagnostic.fetch(:ended)
                      end
                    puts "Generic livepatch mutation diagnostic: #{JSON.generate(diagnostic)}"
                  end
                rescue Exception => diagnostic_error
                  warn "Generic livepatch mutation diagnostic incomplete: #{diagnostic_error.class}: #{diagnostic_error.message}"
                end
              end
            end
            # MUTATION_GENERIC_DIAGNOSTICS_END

            def reverse_set(progress_log = nil)
              observations = []
              members = @captured_set.fetch('members')
              members.each_index.to_a.reverse_each do |index|
                member = members.fetch(index)
                identity = member.fetch('identity')
                baseline = workload_snapshot unless progress_log.nil?
                mutation_succeeds(
                  member, 'disable',
                  "sh -c 'echo 0 > #{shell(patch_dir(identity.fetch('moduleName')))}/enabled'",
                )
                wait_completed_disable(identity.fetch('moduleName'))
                mutation_succeeds(member, 'rmmod', "rmmod #{shell(identity.fetch('moduleName'))}")
                wait_removed(identity.fetch('moduleName'))
                expected_release =
                  if index.zero?
                    @set.fetch('kernelVersion')
                  else
                    members.fetch(index - 1).fetch('release')
                  end
                machine.succeeds("test \"$(uname -r)\" = #{shell(expected_release)}")
                observations << {
                  removedRelease: member.fetch('release'),
                  release: expected_release,
                }
                unless progress_log.nil?
                  progress_log << {
                    removedRelease: member.fetch('release'),
                    release: expected_release,
                    before: baseline,
                    after: workload_progress(baseline),
                  }
                end
              end
              observations
            end
            # F9_GENERIC_REVERSE_SET_END

            def tip_state(member)
              identity = member.fetch('identity')
              dir = shell(patch_dir(identity.fetch('moduleName')))
              module_name = shell(identity.fetch('moduleName'))
              {
                release: machine.succeeds('uname -r')[1].strip,
                enabled: machine.succeeds("cat #{dir}/enabled")[1].strip.to_i,
                transition: machine.succeeds("cat #{dir}/transition")[1].strip.to_i,
                replace: machine.succeeds("cat #{dir}/replace")[1].strip.to_i,
                livepatchInstances: machine.succeeds(
                  "find /sys/kernel/livepatch -mindepth 1 -maxdepth 1 -type d -name #{module_name} | wc -l",
                )[1].strip.to_i,
                moduleInstances: machine.succeeds(
                  "find /sys/module -mindepth 1 -maxdepth 1 -type d -name #{module_name} | wc -l",
                )[1].strip.to_i,
              }
            end

            before(:suite) do
              machine.start
              machine.wait_until_online
              @qualification = qualification_context
              ${lib.optionalString (set.kernelVersion == "6.12.48") (
                (import ../../configs/vpsadminos/livepatch-eligibility.nix { inherit lib; }).suiteCheck
                  qualification
              )}
              @set = @qualification.fetch('planSet')
              @captured_set = @qualification.fetch('capturedSet')
            end

            describe 'generic catalog-selected livepatch set', order: :defined do
              it 'executes the selected semantic profile' do
                validate_capture
                platform = admit_platform
                expect(machine.succeeds('uname -r')[1].strip).to eq(@set.fetch('kernelVersion'))
                @dmesg_start = machine.succeeds('dmesg | wc -l')[1].to_i
                forward = []
                reverse = []
                busy = nil
                aging = nil
                failure_recovery = nil

                if %w[busy-transition aged-transition].include?(ROW.fetch('role'))
                  # Allocate this independent channel before any workload or mutation.
                  prepare_mutation_diagnostics
                end

                case ROW.fetch('role')
                  when 'lifecycle'
                    forward = load_set
                    reverse = reverse_set
                  when 'busy-transition'
                    result = run_workload_transition
                    forward = result.fetch(:forward)
                    reverse = result.fetch(:reverse)
                    busy = result.fetch(:busy)
                  when 'aged-transition'
                    result = run_workload_transition(ROW.fetch('aging'))
                    forward = result.fetch(:forward)
                    reverse = result.fetch(:reverse)
                    busy = result.fetch(:busy)
                    aging = result.fetch(:aging)
                  when 'failure-recovery'
                    forward = load_set
                    tip = @captured_set.fetch('members').last
                    expected_tip = {
                      release: tip.fetch('release'),
                      enabled: 1,
                      transition: 0,
                      replace: 0,
                      livepatchInstances: 1,
                      moduleInstances: 1,
                    }
                    before = tip_state(tip)
                    expect(before).to eq(expected_tip)
                    machine.fails("insmod #{shell(tip.fetch('identity').fetch('module'))}", timeout: 60)
                    after_duplicate = tip_state(tip)
                    expect(after_duplicate).to eq(before)
                    machine.fails("rmmod #{shell(tip.fetch('identity').fetch('moduleName'))}", timeout: 60)
                    after_removal = tip_state(tip)
                    expect(after_removal).to eq(before)
                    reverse = reverse_set
                    failure_recovery = {
                      duplicateInsertionRefused: true,
                      enabledRemovalRefused: true,
                      tipUnchangedAfterDuplicate: true,
                      tipUnchangedAfterRemoval: true,
                      predecessorRestored: true,
                    }
                  else
                    raise "unsupported generic profile role #{ROW.fetch('role')}"
                end

                @captured_set.fetch('members').each do |member|
                  module_name = member.fetch('identity').fetch('moduleName')
                  machine.fails("test -d #{shell(patch_dir(module_name))}")
                  machine.fails("test -d /sys/module/#{shell(module_name)}")
                end
                kernel_output = machine.succeeds("dmesg | tail -n +#{@dmesg_start + 1}")[1]
                fatal_noise_count = kernel_output.scan(KERNEL_FAULT_PATTERN).length
                expect(fatal_noise_count).to eq(0)

                marker = {
                  schemaVersion: 1,
                  contract: 'generic-livepatch-safety-v1',
                  rowId: ROW.fetch('rowId'),
                  setId: ROW.fetch('setId'),
                  profileId: ROW.fetch('profileId'),
                  role: ROW.fetch('role'),
                  platform: platform,
                  members: @set.fetch('members').map { |member| member.fetch('release') },
                  forward: forward,
                  reverse: reverse,
                  busy: busy,
                  aging: aging,
                  failureRecovery: failure_recovery,
                  kernelHealth: {
                    clean: true,
                    fatalNoiseCount: fatal_noise_count,
                  },
                }
                puts "VPSADMINOS_LIVEPATCH_GENERIC_RESULT #{JSON.generate(marker)}"
              end
            end
          '';
        };
    }
  ) args
