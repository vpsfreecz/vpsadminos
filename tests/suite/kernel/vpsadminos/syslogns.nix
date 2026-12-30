{ stableKernel }:
{
  syslogns = {
    description = ''
      Test syslog namespace
    '';

    script = ''
      require 'json'

      # Bind each context and its hooks to a guest; common helpers default to cgv2.
      [
        ['unstable', cgv2, nil],
        ['stable', stable, ['${stableKernel.version}', '${stableKernel.rev}']]
      ].each do |label, guest, expected_kernel|
        describe "#{label} syslogns" do
          prefix = 'ksyslog'
          testcts = [get_container_id(prefix), get_container_id(prefix)]
          host_message = "host-only message #{testcts.join('-')}"
          # Container#syslogns_tag uses a run tag, not necessarily its CT ID.
          host_tag_pattern = "#{Regexp.escape(prefix)}-[0-9a-f]{4}"
          cleanup_ready = false
          cleanup = lambda do
            _, output = guest.succeeds('osctl ct ls -H -o id')
            output.lines.map(&:strip).each do |ctid|
              next unless ctid.start_with?("#{prefix}-")

              guest.succeeds("osctl ct del -f --prune #{ctid}")
            end
          end

          before(:context) do
            guest.start unless guest.running?
            guest.wait_for_osctl_pool('tank')
            guest.wait_until_online
            cleanup_ready = true
            if expected_kernel
              evidence = JSON.parse(guest.succeeds(
                'cat /run/booted-system/etc/vpsadminos/security-evidence.json'
              )[1])
              expect(evidence.fetch('kernelVersion')).to eq(expected_kernel[0])
              expect(evidence.fetch('kernelSourceRevision')).to eq(expected_kernel[1])
              expect(guest.succeeds('uname -r')[1].strip).to eq(expected_kernel[0])
              guest.succeeds('test ! -e /etc/livepatch-regression/admission.json')
              guest.succeeds('test -z "$(find /sys/kernel/livepatch -mindepth 1 -maxdepth 1 -type d -print)"')
            end
            cleanup.call
            testcts.each do |testct|
              guest.all_succeed(
                "osctl ct new --distribution alpine #{testct}",
                "osctl ct start #{testct}"
              )
            end
            guest.succeeds("echo #{host_message} > /dev/kmsg")
          end

          # Also runs when a later setup step fails after creating the first CT.
          after(:context) do
            cleanup.call if cleanup_ready
          end

          testcts.each do |testct|
            context "in container #{testct}" do
              it 'does not see messages from the host' do
                _, output = guest.succeeds("osctl ct exec #{testct} dmesg")
                expect(output).not_to include(host_message)
              end

              it 'can write to kernel log' do
                msg = "write by #{testct}"
                guest.succeeds("osctl ct exec #{testct} sh -c 'echo #{msg} > /dev/kmsg'")

                _, output = guest.succeeds("osctl ct exec #{testct} dmesg")
                expect(output).to match(/^\[\s*\d+\.\d+\] #{Regexp.escape(msg)}$/)
              end

              it 'does not see messages from other containers' do
                other_cts = testcts - [testct]
                other_msgs = []

                other_cts.each do |other_ct|
                  other_msgs << "message from other ct #{other_ct}"
                  guest.succeeds("osctl ct exec #{other_ct} sh -c 'echo #{other_msgs.last} > /dev/kmsg'")

                  _, other_output = guest.succeeds("osctl ct exec #{other_ct} dmesg")
                  expect(other_output).to include(other_msgs.last)
                end

                _, output = guest.succeeds("osctl ct exec #{testct} dmesg")

                other_msgs.each do |msg|
                  expect(output).not_to include(msg)
                end
              end
            end
          end

          context 'on the host' do
            it 'sees host-only message' do
              _, output = guest.succeeds('dmesg')
              expect(output).to include(host_message)
            end

            testcts.each do |testct|
              it "sees messages from container #{testct}" do
                msg = "message for host from #{testct}"
                guest.succeeds("osctl ct exec #{testct} sh -c 'echo #{msg} > /dev/kmsg'")

                _, output = guest.succeeds('dmesg')
                expect(output).to match(/^\[\s*\d+\.\d+\] \[\s*#{host_tag_pattern}\s*\] #{Regexp.escape(msg)}$/)
              end
            end
          end
        end
      end
    '';
  };
}
