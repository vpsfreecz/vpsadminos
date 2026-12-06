# Ordinary boot tests validate the configured stack through the production inventory.
''
  require 'json'
  require 'shellwords'

  def assert_stable_kernel_livepatch(machine, base_release)
    check = lambda do |condition, message|
      raise "stable kernel/livepatch: #{message}" unless condition
    end
    safe_module = ->(name) { name.is_a?(String) && name.match?(/\A[A-Za-z0-9_]+\z/) }
    check.call(base_release.is_a?(String) && base_release.match?(/\A[0-9A-Za-z._+-]+\z/), 'invalid expected base release')
    base_tree = "/run/booted-system/kernel-modules/lib/modules/#{base_release}"
    machine.succeeds("test -d #{Shellwords.escape(base_tree)}")
    release = machine.succeeds('uname -r')[1].strip
    directories = machine.succeeds(<<~'SH')[1].lines.map(&:strip)
      for entry in /sys/kernel/livepatch/*; do
        if [ -d "$entry" ]; then basename -- "$entry"; fi
      done
    SH
    has_monitor = machine.succeeds('if test -e /etc/vpsadminos/livepatch-monitor.json; then echo yes; else echo no; fi')[1].strip
    if has_monitor == 'no'
      check.call(release == base_release, "native release mismatch: #{release.inspect}")
      check.call(machine.succeeds('cat /etc/livepatch-store-path')[1].strip.empty?, 'store path without monitor metadata')
      check.call(directories.empty?, 'livepatch directories without monitor metadata')
      return { base_release: base_release, effective_release: release, modules: [] }
    end
    check.call(has_monitor == 'yes', 'cannot determine monitor presence')
    metadata = JSON.parse(machine.succeeds('cat /etc/vpsadminos/livepatch-monitor.json')[1])
    check.call(metadata.is_a?(Hash), 'monitor must be an object')
    schema = metadata.fetch('schemaVersion')
    check.call(schema.instance_of?(Integer) && [2, 3].include?(schema), 'unsupported monitor schema')
    check.call(metadata.fetch('kernelVersion') == base_release, 'monitor base mismatch')
    configured = metadata.fetch('modules')
    check.call(configured.is_a?(Array) && !configured.empty?, 'configured stack must be nonempty')
    variants = configured.each_with_index.map do |entry, index|
      check.call(entry.is_a?(Hash), 'monitor module must be an object')
      ordinal = entry.fetch('patchVersion')
      check.call(ordinal.instance_of?(Integer) && ordinal == index + 1, 'gapped or unordered configured stack')
      canonical = entry.fetch('module')
      check.call(safe_module.call(canonical), 'invalid canonical module')
      next [canonical] if schema == 2 || !entry.has_key?('acceptedVariants')

      accepted = entry.fetch('acceptedVariants')
      check.call(accepted.is_a?(Array) && !accepted.empty?, 'invalid accepted variants')
      names = accepted.map do |variant|
        check.call(variant.is_a?(Hash), 'accepted variant must be an object')
        name = variant.fetch('module')
        check.call(safe_module.call(name), 'invalid accepted module')
        name
      end
      check.call(names.uniq == names && names.include?(canonical), 'duplicate variants or missing canonical module')
      names
    end
    canonical_names = configured.map { |entry| entry.fetch('module') }
    check.call(canonical_names.uniq == canonical_names, 'duplicate canonical modules')
    status = JSON.parse(machine.succeeds('live-patches status --json')[1])
    status_keys = %w[schemaVersion kind complete currentRelease expectedRelease modules errors]
    check.call(status.is_a?(Hash) && status.keys.sort == status_keys.sort, 'unknown status shape')
    check.call(status.fetch('schemaVersion').instance_of?(Integer) && status.fetch('schemaVersion') == 1, 'unsupported status schema')
    check.call(status.fetch('kind') == 'status' && status.fetch('complete') == true && status.fetch('errors') == [], 'incomplete inventory')
    effective = "#{base_release}.#{configured.length}"
    check.call(release == effective && status.fetch('currentRelease') == effective && status.fetch('expectedRelease') == effective, 'configured stack is not fully active')
    rows = status.fetch('modules')
    check.call(rows.is_a?(Array) && rows.length == configured.length, 'inventory row count mismatch')
    row_keys = %w[ordinal release module configured present enabled transition replace state canonicalModule acceptedVariant]
    rows.each_with_index do |row, index|
      check.call(row.is_a?(Hash) && row.keys.sort == row_keys.sort, 'unknown module status shape')
      ordinal = row.fetch('ordinal')
      check.call(ordinal.instance_of?(Integer) && ordinal == index + 1, 'gapped or unordered inventory')
      check.call(row.fetch('release') == "#{base_release}.#{ordinal}", 'module release mismatch')
      check.call(row.fetch('configured') == true && row.fetch('present') == true && row.fetch('state') == 'active', 'module is not configured and active')
      { 'enabled' => 1, 'transition' => 0, 'replace' => 0 }.each do |field, expected|
        check.call(row.fetch(field).instance_of?(Integer) && row.fetch(field) == expected, "invalid #{field}")
      end
      canonical = canonical_names[index]
      selected = row.fetch('module')
      check.call(row.fetch('canonicalModule') == canonical && variants[index].include?(selected), 'unexpected module selection')
      check.call(row.fetch('acceptedVariant') == (selected == canonical ? 'canonical' : 'accepted'), 'inconsistent variant selection')
      machine.succeeds("test -d /sys/kernel/livepatch/#{selected} && test -d /sys/module/#{selected}")
      link = "/lib/modules/#{base_release}.#{ordinal}"
      machine.succeeds("test -L #{Shellwords.escape(link)}")
      resolved = machine.succeeds("readlink -f -- #{Shellwords.escape(link)}")[1].strip
      booted = machine.succeeds("readlink -f -- #{Shellwords.escape(base_tree)}")[1].strip
      check.call(!booted.empty? && resolved == booted, 'release module link is not the booted base tree')
    end
    selected_names = rows.map { |row| row.fetch('module') }
    check.call(selected_names.uniq == selected_names && directories.sort == selected_names.sort, 'extra or duplicate livepatch directories')
    { base_release: base_release, effective_release: effective, modules: rows }
  end
''
