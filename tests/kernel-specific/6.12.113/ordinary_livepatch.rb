require 'json'

# Private to this exact target; a captured .6 is not a native boot even though
# its short-affinity result is the same. The boot gate owns module verification.
class OrdinaryLivepatch113
  def initialize(expected)
    @expected = expected
    @boot_id = nil
  end

  def affinity_fixed?
    @expected && @expected.fetch('plan').fetch('members').length >= 7
  end

  def global_loads?
    @expected && @expected.fetch('plan').fetch('members').length <= 7
  end

  def verify!(machine)
    before = boot_id(machine)
    raise 'unexpected boot identity change' if @boot_id && before != @boot_id

    if @expected
      admission = JSON.parse(machine.succeeds('cat /etc/livepatch-regression/admission.json')[1])
      raise 'wrong exact livepatch admission' unless admission == @expected

      # The successful gate creates an empty regular file, not a nonempty one.
      machine.succeeds('test -f /run/livepatch-regression/verified')
      release = machine.succeeds('uname -r')[1].strip
      raise 'wrong admitted uname' unless release == @expected.fetch('tipRelease')
      raise 'wrong admitted architecture' unless machine.succeeds('uname -m')[1].strip == 'x86_64'

      evidence = JSON.parse(machine.succeeds(
        'cat /run/booted-system/etc/vpsadminos/security-evidence.json'
      )[1])
      raise 'wrong admitted kernel version' unless evidence.fetch('kernelVersion') == '6.12.113'
      raise 'wrong admitted source revision' unless evidence.fetch('revision') == @expected.fetch('sourceRevision')
      raise 'admitted source is not clean' unless evidence.fetch('revisionDirty') == false
    else
      raise 'wrong native uname' unless machine.succeeds('uname -r')[1].strip == '6.12.113'

      machine.succeeds('test ! -e /etc/livepatch-regression/admission.json && ' \
                       'test ! -e /run/livepatch-regression/verified')
      machine.succeeds('test -z "$(find /sys/kernel/livepatch -mindepth 1 -maxdepth 1 -type d -print)"')
    end

    raise 'boot changed during admission check' unless boot_id(machine) == before

    @boot_id ||= before
    true
  end

  protected

  def boot_id(machine)
    value = machine.succeeds('cat /proc/sys/kernel/random/boot_id')[1].strip
    raise 'empty boot identity' if value.empty?

    value
  end
end
