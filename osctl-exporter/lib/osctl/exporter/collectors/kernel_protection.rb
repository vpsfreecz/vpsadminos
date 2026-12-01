require 'json'
require 'digest'
require 'open3'
require 'osctl/exporter/collectors/base'

module OsCtl::Exporter
  class Collectors::KernelProtection < Collectors::Base
    EBPF_CONFIG_PATH = '/etc/vpsadminos/ebpf-livepatch-monitor.json'.freeze
    LIVEPATCH_CONFIG_PATH = '/etc/vpsadminos/livepatch-monitor.json'.freeze
    BOOTED_LIVEPATCH_CONFIG_PATH = '/run/booted-system/etc/vpsadminos/livepatch-monitor.json'.freeze
    KERNEL_NOTES_PATH = '/sys/kernel/notes'.freeze
    BOOTED_KERNEL_IMAGE_PATH = '/run/booted-system/kernel'.freeze
    LIVEPATCH_SYSFS = '/sys/kernel/livepatch'.freeze
    MODULE_SYSFS = '/sys/module'.freeze

    class ProbeError < StandardError; end

    def setup
      add_metric(
        :bpf_program_required,
        :gauge,
        :kernel_bpf_program_required,
        docstring: 'Required vpsAdminOS BPF livepatch program',
        labels: %i[program since_kernel until_kernel]
      )
      add_metric(
        :bpf_program_loaded,
        :gauge,
        :kernel_bpf_program_loaded,
        docstring: 'Whether all expected kernel BPF programs are attached',
        labels: %i[program since_kernel until_kernel]
      )
      add_metric(
        :livepatch_required,
        :gauge,
        :kernel_livepatch_required,
        docstring: 'Required vpsAdminOS kernel livepatch module',
        labels: %i[module patch_version]
      )
      add_metric(
        :livepatch_loaded,
        :gauge,
        :kernel_livepatch_loaded,
        docstring: 'Whether the kernel livepatch module is enabled and stable',
        labels: %i[module patch_version]
      )
      add_metric(
        :livepatch_transition,
        :gauge,
        :kernel_livepatch_transition,
        docstring: 'Whether the kernel livepatch module is transitioning',
        labels: %i[module patch_version]
      )
      add_metric(
        :monitoring_success,
        :gauge,
        :kernel_protection_monitoring_success,
        docstring: 'Whether vpsAdminOS kernel protection monitoring succeeded',
        labels: %i[component]
      )
    end

    def collect(_client)
      collect_bpf
      collect_livepatch
    end

    protected

    def collect_bpf
      cfg = read_json_config(EBPF_CONFIG_PATH, 'bpf')
      return if cfg.nil?

      programs = Array(cfg['programs'])
      programs.each do |program|
        @bpf_program_required.set(1, labels: bpf_program_labels(program))
      end

      loaded_bpf_names = []
      success = 1

      begin
        loaded_bpf_names = loaded_bpf_program_names(cfg.fetch('bpftool'))
      rescue KeyError, ProbeError
        success = 0
      end

      programs.each do |program|
        labels = bpf_program_labels(program)
        required_bpf_names = Array(program['bpfPrograms'])
        loaded =
          !required_bpf_names.empty? && required_bpf_names.all? do |name|
            loaded_bpf_names.include?(name)
          end

        @bpf_program_loaded.set(loaded ? 1 : 0, labels:)
      end

      @monitoring_success.set(success, labels: { component: 'bpf' })
    rescue StandardError
      @monitoring_success.set(0, labels: { component: 'bpf' })
    end

    def collect_livepatch
      cfg = read_livepatch_config(LIVEPATCH_CONFIG_PATH)
      return if cfg.nil?

      metadata_success = true
      entries = []
      states, sysfs_readable, sysfs_success = livepatch_states
      variant_schema = cfg['schemaVersion'] == 3

      begin
        if variant_schema
          # Selected-stack requirements must never be replaced by an older
          # booted generation that does not understand accepted variants.
          entries = livepatch_entries(cfg)
          entries = select_livepatch_variants(entries, states, cfg.fetch('appliedMarkerDirectory'))
          unless livepatch_kernel_matches?(cfg) || accepted_livepatch_boot?(cfg, entries, states)
            raise ProbeError, 'Selected livepatch stack does not match the booted kernel'
          end
        end
        unless variant_schema || livepatch_kernel_matches?(cfg)
          # An OS switch does not replace the running kernel. The booted
          # generation retains its matching livepatch requirements and module.
          cfg = read_livepatch_config(BOOTED_LIVEPATCH_CONFIG_PATH)
          unless cfg && livepatch_kernel_matches?(cfg)
            raise ProbeError, 'Missing matching booted livepatch configuration'
          end
        end

        entries = livepatch_entries(cfg) unless variant_schema
      rescue StandardError
        metadata_success = false
      end

      entries.each do |entry|
        @livepatch_required.set(1, labels: livepatch_labels(entry))
      end

      labels_by_module = entries.to_h do |entry|
        [entry.fetch('module'), livepatch_labels(entry)]
      end

      if sysfs_readable
        (labels_by_module.keys | states.keys).sort.each do |mod|
          labels = labels_by_module.fetch(mod, { module: mod, patch_version: '' })
          state = states[mod]
          next if states.has_key?(mod) && state.nil?

          state ||= { enabled: false, transition: false }
          loaded = state[:enabled] && !state[:transition] && (!variant_schema || metadata_success)
          @livepatch_loaded.set(loaded ? 1 : 0, labels:)
          @livepatch_transition.set(state[:transition] ? 1 : 0, labels:)
        end
      end

      success = metadata_success && sysfs_success
      @monitoring_success.set(success ? 1 : 0, labels: { component: 'livepatch' })
    rescue StandardError
      @monitoring_success.set(0, labels: { component: 'livepatch' })
    end

    def read_livepatch_config(path)
      return unless File.file?(path)

      JSON.parse(File.read(path))
    rescue JSON::ParserError, SystemCallError => e
      raise ProbeError, e.message
    end

    def read_json_config(path, component)
      return unless File.file?(path)

      JSON.parse(File.read(path))
    rescue JSON::ParserError, SystemCallError
      @monitoring_success.set(0, labels: { component: })
      nil
    end

    def livepatch_kernel_matches?(cfg)
      if cfg.has_key?('kernelImage') && File.realpath(BOOTED_KERNEL_IMAGE_PATH) != cfg.fetch('kernelImage')
        return false
      end

      # Older generations did not record the build notes. Preserve their
      # schema, including when reached through the host-owned booted symlink.
      return true unless cfg.has_key?('kernelNotes')

      expected = File.binread(cfg.fetch('kernelNotes'))
      !expected.empty? && expected == File.binread(KERNEL_NOTES_PATH)
    end

    def livepatch_entries(cfg)
      entries =
        if cfg.has_key?('modules')
          unless cfg['schemaVersion'].is_a?(Integer) && [2, 3].include?(cfg['schemaVersion'])
            raise ProbeError, 'Unsupported livepatch monitor schema'
          end
          unless cfg['modules'].is_a?(Array) && !cfg['modules'].empty?
            raise ProbeError, 'Invalid livepatch module list'
          end

          cfg['modules'].each do |entry|
            unless entry.is_a?(Hash) && entry['patches'].is_a?(Array)
              raise ProbeError, 'Invalid livepatch module entry'
            end
          end
        else
          [cfg]
        end

      validate_variant_metadata(cfg, entries) if cfg['schemaVersion'] == 3

      modules = entries.map do |entry|
        raise ProbeError, 'Invalid livepatch module entry' unless entry.is_a?(Hash)

        mod = entry.fetch('module')
        patch_version = entry.fetch('patchVersion')
        unless mod.is_a?(String) && !mod.empty? && patch_version.is_a?(Integer) && patch_version > 0
          raise ProbeError, 'Invalid livepatch module identity'
        end

        mod
      end

      raise ProbeError, 'Duplicate livepatch module' unless modules.uniq.length == modules.length

      entries
    rescue KeyError => e
      raise ProbeError, e.message
    end

    def validate_variant_metadata(cfg, entries)
      keys = %w[appliedMarkerDirectory kernelImage kernelNotes kernelVersion modules schemaVersion]
      keys << 'acceptedBoots' if cfg.has_key?('acceptedBoots')
      unless cfg.keys.sort == keys.sort &&
             %w[kernelImage kernelNotes kernelVersion].all? { |key| cfg[key].is_a?(String) && !cfg[key].empty? } &&
             cfg['appliedMarkerDirectory'].is_a?(String) && cfg['appliedMarkerDirectory'].start_with?('/') &&
             cfg['appliedMarkerDirectory'] != '/' && !cfg['appliedMarkerDirectory'].include?("\0") &&
             cfg['appliedMarkerDirectory'].split('/').drop(1).none? { |part| ['', '.', '..'].include?(part) } &&
             !cfg['appliedMarkerDirectory'].end_with?('/')
        raise ProbeError, 'Invalid selected-stack kernel authority'
      end

      names = []
      entries.each_with_index do |entry, index|
        keys = %w[kernelImage kernelNotes module patchVersion patches]
        keys << 'acceptedVariants' if entry.has_key?('acceptedVariants')
        unless entry.keys.sort == keys.sort && entry['patchVersion'] == index + 1 &&
               entry['module'].is_a?(String) && entry['module'].match?(/\A[A-Za-z_][A-Za-z0-9_]*\z/)
          raise ProbeError, 'Invalid selected-stack entry'
        end

        variants = entry['acceptedVariants']
        if variants
          unless variants.is_a?(Array) && variants.length >= 2 &&
                 variants.first.is_a?(Hash) && variants.first['module'] == entry['module']
            raise ProbeError, 'Invalid accepted variant list'
          end

          variants.each do |variant|
            unless variant.is_a?(Hash) && variant.keys.sort == %w[buildIdHex module] &&
                   variant['module'].is_a?(String) && variant['module'].match?(/\A[A-Za-z_][A-Za-z0-9_]*\z/) &&
                   variant['buildIdHex'].is_a?(String) && variant['buildIdHex'].match?(/\A(?:[0-9a-f]{2})+\z/)
              raise ProbeError, 'Invalid accepted variant identity'
            end

            names << variant['module']
          end
        else
          names << entry['module']
        end
      end
      raise ProbeError, 'Duplicate accepted variant identity' unless names.uniq.length == names.length

      validate_accepted_boots(cfg, entries)
    end

    def validate_accepted_boots(cfg, entries)
      boots = cfg.fetch('acceptedBoots', [])
      raise ProbeError, 'Invalid accepted boot list' unless boots.is_a?(Array)

      root = entries.first
      variants = root.fetch('acceptedVariants', []).map { |variant| variant.fetch('module') } - [root.fetch('module')]
      images = boots.map do |boot|
        unless boot.is_a?(Hash) && boot.keys.sort == %w[kernelImage kernelImageSha256 kernelNotesSha256 requiredModule] &&
               boot['kernelImage'].is_a?(String) && boot['kernelImage'].match?(%r{\A/nix/store/[0123456789abcdfghijklmnpqrsvwxyz]{32}-linux-#{Regexp.escape(cfg.fetch('kernelVersion'))}/bzImage\z}) &&
               %w[kernelImageSha256 kernelNotesSha256].all? { |key| boot[key].is_a?(String) && boot[key].match?(/\A[0-9a-f]{64}\z/) } &&
               variants.include?(boot['requiredModule'])
          raise ProbeError, 'Invalid accepted boot identity'
        end

        boot.fetch('kernelImage')
      end
      raise ProbeError, 'Duplicate accepted boot image' unless images.uniq.length == images.length
    end

    def accepted_livepatch_boot?(cfg, entries, states)
      image = File.realpath(BOOTED_KERNEL_IMAGE_PATH)
      boots = cfg.fetch('acceptedBoots', []).select { |boot| boot.fetch('kernelImage') == image }
      return false unless boots.length == 1

      boot = boots.first
      mod = boot.fetch('requiredModule')
      state = states[mod]
      return false unless entries.first.fetch('module') == mod && state && state[:enabled] && !state[:transition]
      return false unless Digest::SHA256.file(image).hexdigest == boot.fetch('kernelImageSha256')

      notes = File.binread(KERNEL_NOTES_PATH)
      !notes.empty? && Digest::SHA256.hexdigest(notes) == boot.fetch('kernelNotesSha256')
    end

    def select_livepatch_variants(entries, states, marker_directory)
      allowed = entries.flat_map { |entry| entry.fetch('acceptedVariants', [{ 'module' => entry['module'] }]).map { |v| v.fetch('module') } }
      raise ProbeError, 'Unknown livepatch runtime identity' unless (states.keys - allowed).empty?

      if livepatch_entry_present?(marker_directory)
        raise ProbeError, 'Invalid livepatch marker directory' unless File.lstat(marker_directory).directory?

        Dir.children(marker_directory).grep(/\.applied-at\z/).each do |name|
          mod = name.delete_suffix('.applied-at')
          raise ProbeError, 'Invalid owned livepatch marker name' unless mod.match?(/\A[A-Za-z_][A-Za-z0-9_]*\z/)
          next if allowed.include?(mod)

          raise ProbeError, 'Unknown owned livepatch module' if livepatch_entry_present?(File.join(MODULE_SYSFS, mod))
        end
      end

      entries.map do |entry|
        variants = entry.fetch('acceptedVariants', [{ 'module' => entry['module'] }])
        observed = variants.select do |variant|
          mod = variant.fetch('module')
          livepatch_entry_present?(File.join(LIVEPATCH_SYSFS, mod)) ||
            livepatch_entry_present?(File.join(MODULE_SYSFS, mod)) ||
            livepatch_entry_present?(File.join(marker_directory, "#{mod}.applied-at"))
        end
        raise ProbeError, 'Ambiguous livepatch runtime variants' if observed.length > 1
        next entry if observed.empty?

        variant = observed.first
        mod = variant.fetch('module')
        raise ProbeError, 'Missing livepatch runtime state' if states[mod].nil?
        raise ProbeError, 'Missing livepatch runtime module' unless File.directory?(File.join(MODULE_SYSFS, mod))
        raise ProbeError, 'Non-additive livepatch runtime state' if read_boolean_sysfs(File.join(LIVEPATCH_SYSFS, mod, 'replace'))

        marker = File.join(marker_directory, "#{mod}.applied-at")
        marker_stat = File.lstat(marker)
        raise ProbeError, 'Missing regular owned livepatch marker' unless marker_stat.file?

        if mod != entry.fetch('module')
          File.open(marker, File::RDONLY | File::NOFOLLOW | File::NONBLOCK) do |file|
            raise ProbeError, 'Invalid owned livepatch marker' unless file.stat.file?

            timestamp = file.read(64).sub(/\n+\z/, '')
            unless file.eof? && timestamp.match?(/\A[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z\z/)
              raise ProbeError, 'Invalid owned livepatch timestamp'
            end
          end
        end

        if variant.has_key?('buildIdHex')
          note = File.binread(File.join(MODULE_SYSFS, mod, 'notes/.note.gnu.build-id'))
          raise ProbeError, 'Livepatch runtime build-ID differs' unless note.unpack1('H*') == variant.fetch('buildIdHex')
        end
        entry.merge('module' => mod)
      end
    end

    def livepatch_entry_present?(path)
      File.lstat(path)
      true
    rescue Errno::ENOENT
      false
    end

    def livepatch_labels(entry)
      {
        module: entry.fetch('module'),
        patch_version: entry.fetch('patchVersion').to_s
      }
    end

    def bpf_program_labels(program)
      {
        program: program.fetch('name'),
        since_kernel: program.fetch('sinceKernel'),
        until_kernel: program['untilKernel'] || ''
      }
    end

    def loaded_bpf_program_names(bpftool)
      programs = bpftool_json(bpftool, 'prog', 'show')
      links = bpftool_json(bpftool, 'link', 'show')
      linked_program_ids = links.filter_map { |link| link_program_id(link) }.map(&:to_i)

      programs.filter_map do |program|
        program['name'] if linked_program_ids.include?(program['id'].to_i)
      end
    end

    def link_program_id(link)
      link['prog_id'] || link.dig('prog', 'id')
    end

    def bpftool_json(bpftool, *args)
      stdout, stderr, status = Open3.capture3(bpftool, '-j', *args)

      unless status.success?
        raise ProbeError, "bpftool #{args.join(' ')} failed: #{stderr.strip}"
      end

      JSON.parse(stdout)
    rescue Errno::ENOENT, JSON::ParserError => e
      raise ProbeError, e.message
    end

    def livepatch_states
      return [{}, true, true] unless Dir.exist?(LIVEPATCH_SYSFS)

      success = true
      states = Dir.children(LIVEPATCH_SYSFS).sort.each_with_object({}) do |entry, ret|
        mod_dir = File.join(LIVEPATCH_SYSFS, entry)
        next unless File.directory?(mod_dir)

        begin
          enabled = read_boolean_sysfs(File.join(mod_dir, 'enabled'))
          transition = read_boolean_sysfs(File.join(mod_dir, 'transition'))
          ret[entry] = { enabled:, transition: }
        rescue ProbeError
          success = false
          ret[entry] = nil
        end
      end

      [states, true, success]
    rescue SystemCallError
      [{}, false, false]
    end

    def read_boolean_sysfs(path)
      value = File.read(path).strip
      raise ProbeError, "Invalid boolean value in #{path}" unless %w[0 1].include?(value)

      value == '1'
    rescue SystemCallError => e
      raise ProbeError, e.message
    end
  end
end
