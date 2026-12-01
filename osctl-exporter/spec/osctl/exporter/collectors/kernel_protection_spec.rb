# frozen_string_literal: true

require 'fileutils'
require 'shellwords'
require 'spec_helper'

RSpec.describe OsCtl::Exporter::Collectors::KernelProtection do
  let(:registry) { OsCtl::Exporter::Registry.new }
  let(:collector) { described_class.new(instance_double(OsCtl::Exporter::Collector), registry) }

  def status(success)
    instance_double(Process::Status, success?: success, exitstatus: success ? 0 : 1)
  end

  def write_json(path, value)
    File.write(path, JSON.generate(value))
  end

  def collect
    collect_with_registry_swap(registry, collector, build_disconnected_osctld_client)
  end

  def write_livepatch_state(sysfs, mod, enabled: 1, transition: 0, replace: 0)
    path = File.join(sysfs, mod)
    FileUtils.mkdir_p(path)
    File.write(File.join(path, 'enabled'), "#{enabled}\n")
    File.write(File.join(path, 'transition'), "#{transition}\n")
    File.write(File.join(path, 'replace'), "#{replace}\n")
  end

  it 'exports required and attached BPF livepatch programs' do
    with_tmpdir do |dir|
      ebpf_config = File.join(dir, 'ebpf.json')
      stub_const("#{described_class}::EBPF_CONFIG_PATH", ebpf_config)
      stub_const("#{described_class}::LIVEPATCH_CONFIG_PATH", File.join(dir, 'missing-livepatch.json'))

      write_json(
        ebpf_config,
        {
          'bpftool' => '/bin/bpftool',
          'kernelVersion' => '6.12.87',
          'programs' => [
            {
              'name' => 'ptrace_mm_guard',
              'sinceKernel' => '5.7',
              'untilKernel' => nil,
              'bpfPrograms' => ['ptrace_mm_guard']
            },
            {
              'name' => 'override_uname',
              'sinceKernel' => '5.4',
              'untilKernel' => '6.12.99',
              'bpfPrograms' => %w[uname_fentry uname_fexit]
            }
          ]
        }
      )

      allow(Open3).to receive(:capture3)
        .with('/bin/bpftool', '-j', 'prog', 'show')
        .and_return(
          [
            JSON.generate(
              [
                { 'id' => 10, 'name' => 'ptrace_mm_guard' },
                { 'id' => 11, 'name' => 'uname_fentry' },
                { 'id' => 12, 'name' => 'uname_fexit' }
              ]
            ),
            '',
            status(true)
          ]
        )
      allow(Open3).to receive(:capture3)
        .with('/bin/bpftool', '-j', 'link', 'show')
        .and_return(
          [
            JSON.generate(
              [
                { 'id' => 1, 'prog_id' => 10 },
                { 'id' => 2, 'prog' => { 'id' => 11 } }
              ]
            ),
            '',
            status(true)
          ]
        )

      collect

      expect(metric_values(registry.get(:kernel_bpf_program_required))).to eq(
        {
          { program: 'ptrace_mm_guard', since_kernel: '5.7', until_kernel: '' } => 1.0,
          { program: 'override_uname', since_kernel: '5.4', until_kernel: '6.12.99' } => 1.0
        }
      )
      expect(metric_values(registry.get(:kernel_bpf_program_loaded))).to eq(
        {
          { program: 'ptrace_mm_guard', since_kernel: '5.7', until_kernel: '' } => 1.0,
          { program: 'override_uname', since_kernel: '5.4', until_kernel: '6.12.99' } => 0.0
        }
      )
      expect(metric_values(registry.get(:kernel_protection_monitoring_success))).to eq(
        { { component: 'bpf' } => 1.0 }
      )
    end
  end

  it 'clears stale BPF loaded values when bpftool fails' do
    with_tmpdir do |dir|
      ebpf_config = File.join(dir, 'ebpf.json')
      labels = { program: 'ptrace_mm_guard', since_kernel: '5.7', until_kernel: '' }
      stub_const("#{described_class}::EBPF_CONFIG_PATH", ebpf_config)
      stub_const("#{described_class}::LIVEPATCH_CONFIG_PATH", File.join(dir, 'missing-livepatch.json'))

      write_json(
        ebpf_config,
        {
          'bpftool' => '/bin/bpftool',
          'programs' => [
            {
              'name' => 'ptrace_mm_guard',
              'sinceKernel' => '5.7',
              'untilKernel' => nil,
              'bpfPrograms' => ['ptrace_mm_guard']
            }
          ]
        }
      )

      allow(Open3).to receive(:capture3)
        .with('/bin/bpftool', '-j', 'prog', 'show')
        .and_return(
          [JSON.generate([{ 'id' => 10, 'name' => 'ptrace_mm_guard' }]), '', status(true)],
          ['', 'bpftool failed', status(false)]
        )
      allow(Open3).to receive(:capture3)
        .with('/bin/bpftool', '-j', 'link', 'show')
        .and_return([JSON.generate([{ 'id' => 1, 'prog_id' => 10 }]), '', status(true)])

      collect
      expect(metric_values(registry.get(:kernel_bpf_program_loaded))).to eq({ labels => 1.0 })

      collect
      expect(metric_values(registry.get(:kernel_bpf_program_required))).to eq({ labels => 1.0 })
      expect(metric_values(registry.get(:kernel_bpf_program_loaded))).to eq({ labels => 0.0 })
      expect(metric_values(registry.get(:kernel_protection_monitoring_success))).to eq(
        { { component: 'bpf' } => 0.0 }
      )
    end
  end

  def with_livepatch_kernel_configs
    with_tmpdir do |dir|
      current = File.join(dir, 'current.json')
      booted = File.join(dir, 'booted.json')
      expected = File.join(dir, 'expected-notes')
      running = File.join(dir, 'running-notes')
      sysfs = File.join(dir, 'livepatch')
      image = File.join(dir, 'kernel-image')
      booted_image = File.join(dir, 'booted-image')
      stub_const("#{described_class}::EBPF_CONFIG_PATH", File.join(dir, 'missing-ebpf.json'))
      stub_const("#{described_class}::LIVEPATCH_CONFIG_PATH", current)
      stub_const("#{described_class}::BOOTED_LIVEPATCH_CONFIG_PATH", booted)
      stub_const("#{described_class}::KERNEL_NOTES_PATH", running)
      stub_const("#{described_class}::LIVEPATCH_SYSFS", sysfs)
      stub_const("#{described_class}::MODULE_SYSFS", File.join(dir, 'modules'))
      stub_const("#{described_class}::BOOTED_KERNEL_IMAGE_PATH", booted_image)
      File.write(image, 'kernel-image')
      File.symlink(image, booted_image)
      File.binwrite(expected, "new-kernel\x00notes")
      File.binwrite(running, "new-kernel\x00notes")
      write_json(current, {
                   'module' => 'livepatch_6_nfs_cancel', 'patchVersion' => 6,
                   'kernelNotes' => expected, 'kernelImage' => image
                 })
      write_livepatch_state(sysfs, 'livepatch_6_nfs_cancel')
      yield booted, running, expected, sysfs
    end
  end

  def variant_config
    old = JSON.parse(File.read(described_class::LIVEPATCH_CONFIG_PATH))
    entry = old.slice('module', 'patchVersion', 'kernelNotes', 'kernelImage').merge(
      'patchVersion' => 1, 'patches' => [],
      'acceptedVariants' => [
        { 'module' => old.fetch('module'), 'buildIdHex' => '63616e6f6e6963616c' },
        { 'module' => 'lp_published_root', 'buildIdHex' => '7075626c6973686564' }
      ]
    )
    { 'schemaVersion' => 3, 'kernelVersion' => '6.12.113',
      'appliedMarkerDirectory' => File.join(File.dirname(old.fetch('kernelNotes')), 'markers'),
      'kernelImage' => old.fetch('kernelImage'), 'kernelNotes' => old.fetch('kernelNotes'),
      'modules' => [entry] }
  end

  def write_module_note(mod, bytes)
    directory = File.join(described_class::MODULE_SYSFS, mod, 'notes')
    FileUtils.mkdir_p(directory)
    File.binwrite(File.join(directory, '.note.gnu.build-id'), bytes)
    marker_directory = JSON.parse(File.read(described_class::LIVEPATCH_CONFIG_PATH)).fetch('appliedMarkerDirectory')
    FileUtils.mkdir_p(marker_directory)
    File.write(File.join(marker_directory, "#{mod}.applied-at"), "2026-12-01T00:00:00Z\n")
  end

  def with_accepted_boot
    with_livepatch_kernel_configs do |booted, running, _expected, sysfs|
      cfg = variant_config
      image = cfg.fetch('kernelImage')
      accepted_image = '/nix/store/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa-linux-6.12.113/bzImage'
      File.binwrite(running, "older-kernel\x00notes")
      cfg['acceptedBoots'] = [{
        'kernelImage' => accepted_image,
        'kernelImageSha256' => Digest::SHA256.file(image).hexdigest,
        'kernelNotesSha256' => Digest::SHA256.file(running).hexdigest,
        'requiredModule' => 'lp_published_root'
      }]
      (2..5).each do |ordinal|
        cfg['modules'] << cfg.fetch('modules').first.except('acceptedVariants').merge(
          'module' => "lp_descendant_#{ordinal}", 'patchVersion' => ordinal
        )
      end
      write_json(described_class::LIVEPATCH_CONFIG_PATH, cfg)
      FileUtils.rm_rf(File.join(sysfs, 'livepatch_6_nfs_cancel'))
      write_livepatch_state(sysfs, 'lp_published_root')
      write_module_note('lp_published_root', 'published')
      # Alias the immutable store image to disposable bytes without writing to
      # the store. The collector must hash the resolved host boot image only.
      allow(File).to receive(:realpath).and_call_original
      allow(File).to receive(:realpath).with(described_class::BOOTED_KERNEL_IMAGE_PATH).and_return(accepted_image)
      allow(Digest::SHA256).to receive(:file).and_wrap_original do |original, path|
        original.call(path == accepted_image ? image : path)
      end
      allow(File).to receive(:read).and_wrap_original do |original, path, *args|
        raise 'booted requirement fallback is forbidden' if path == booted

        original.call(path, *args)
      end
      yield cfg, sysfs, running, image
    end
  end

  def expect_boot_refusal
    collect
    expect(metric_values(registry.get(:kernel_protection_monitoring_success))).to eq(
      { { component: 'livepatch' } => 0.0 }
    )
    expect(metric_values(registry.get(:kernel_livepatch_loaded)).values).to all(eq(0.0))
  end

  it 'accepts the exact older boot with healthy published root and retains all current descendants' do
    with_accepted_boot do |cfg, sysfs|
      collect
      required = metric_values(registry.get(:kernel_livepatch_required))
      expect(required.length).to eq(5)
      expect(required.keys.map { |labels| labels.fetch(:module) }).to eq(
        ['lp_published_root', *Array(2..5).map { |i| "lp_descendant_#{i}" }]
      )
      expect(metric_values(registry.get(:kernel_livepatch_loaded))).to eq(
        required.transform_values.with_index { |_value, i| i == 0 ? 1.0 : 0.0 }
      )
      expect(metric_values(registry.get(:kernel_protection_monitoring_success))).to eq(
        { { component: 'livepatch' } => 1.0 }
      )
      expect(Digest::SHA256).to have_received(:file).with(cfg.fetch('acceptedBoots').first.fetch('kernelImage'))
      write_livepatch_state(sysfs, 'lp_descendant_2')
      write_module_note('lp_descendant_2', 'descendant')
      collect
      expect(metric_values(registry.get(:kernel_livepatch_required))).to eq(required)
      expect(metric_values(registry.get(:kernel_livepatch_loaded)).values.count(1.0)).to eq(2)
      FileUtils.rm_rf(File.join(sysfs, 'lp_descendant_2'))
      FileUtils.rm_rf(File.join(described_class::MODULE_SYSFS, 'lp_descendant_2'))
      File.unlink(File.join(cfg.fetch('appliedMarkerDirectory'), 'lp_descendant_2.applied-at'))
      collect
      expect(metric_values(registry.get(:kernel_livepatch_required))).to eq(required)
      expect(metric_values(registry.get(:kernel_livepatch_loaded)).values.count(1.0)).to eq(1)
    end
  end

  it 'clears older-boot protection on changed path, image or kernel notes without a fallback' do
    %w[path image notes empty-notes missing-notes unreadable-notes unreadable-image].each do |fault|
      with_accepted_boot do |_cfg, _sysfs, running, image|
        collect
        expect(metric_values(registry.get(:kernel_livepatch_loaded)).values).to include(1.0)
        case fault
        when 'path'
          allow(File).to receive(:realpath).with(described_class::BOOTED_KERNEL_IMAGE_PATH).and_return(
            '/nix/store/bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb-linux-6.12.113/bzImage'
          )
        when 'image' then File.write(image, 'changed image')
        when 'notes' then File.write(running, 'changed notes')
        when 'empty-notes' then File.write(running, '')
        when 'missing-notes' then File.unlink(running)
        when 'unreadable-notes'
          allow(File).to receive(:binread).and_call_original
          allow(File).to receive(:binread).with(running).and_raise(Errno::EACCES)
        when 'unreadable-image'
          allow(Digest::SHA256).to receive(:file).and_raise(Errno::EACCES)
        end
        expect_boot_refusal
        expect(metric_values(registry.get(:kernel_livepatch_required)).length).to eq(5)
      end
    end
  end

  it 'requires an observed healthy exact legacy root before granting older-boot authority' do
    %w[canonical absent disabled transition replace note timestamp module-residue marker-residue probe].each do |fault|
      with_accepted_boot do |cfg, sysfs|
        collect
        expect(metric_values(registry.get(:kernel_livepatch_loaded)).values).to include(1.0)
        case fault
        when 'canonical', 'absent'
          FileUtils.rm_rf(File.join(sysfs, 'lp_published_root'))
          FileUtils.rm_rf(File.join(described_class::MODULE_SYSFS, 'lp_published_root'))
          File.unlink(File.join(cfg.fetch('appliedMarkerDirectory'), 'lp_published_root.applied-at'))
          if fault == 'canonical'
            write_livepatch_state(sysfs, 'livepatch_6_nfs_cancel')
            write_module_note('livepatch_6_nfs_cancel', 'canonical')
          end
        when 'disabled' then write_livepatch_state(sysfs, 'lp_published_root', enabled: 0)
        when 'transition' then write_livepatch_state(sysfs, 'lp_published_root', transition: 1)
        when 'replace' then write_livepatch_state(sysfs, 'lp_published_root', replace: 1)
        when 'note'
          File.unlink(File.join(described_class::MODULE_SYSFS, 'lp_published_root/notes/.note.gnu.build-id'))
        when 'timestamp'
          File.write(File.join(cfg.fetch('appliedMarkerDirectory'), 'lp_published_root.applied-at'), 'invalid timestamp')
        when 'module-residue'
          File.symlink('/absent-module', File.join(described_class::MODULE_SYSFS, 'livepatch_6_nfs_cancel'))
        when 'marker-residue'
          File.symlink('/absent-marker', File.join(cfg.fetch('appliedMarkerDirectory'), 'livepatch_6_nfs_cancel.applied-at'))
        when 'probe'
          allow(File).to receive(:read).with(File.join(sysfs, 'lp_published_root/enabled')).and_raise(Errno::EACCES)
        end
        expect_boot_refusal
      end
    end
  end

  it 'rejects malformed, duplicate or unbound older-boot metadata' do
    with_accepted_boot do |cfg|
      boot = cfg.fetch('acceptedBoots').first
      invalid = [nil, {}, [nil], [{}], [boot, boot], [boot, boot.merge('kernelNotesSha256' => '0' * 64)]]
      invalid.concat([
        { 'kernelImage' => '/tmp/kernel/bzImage' },
        { 'kernelImage' => boot.fetch('kernelImage').sub('6.12.113', '6.12.114') },
        { 'kernelImage' => boot.fetch('kernelImage').sub('/bzImage', '/../bzImage') },
        { 'kernelImage' => nil }, { 'kernelImageSha256' => 'BAD' }, { 'kernelNotesSha256' => 1 },
        { 'requiredModule' => 'livepatch_6_nfs_cancel' }, { 'requiredModule' => 'unknown' },
        { 'requiredModule' => 'lp_descendant_2' }, { 'sourceRevision' => 'a' * 40 }
      ].map { |mutation| [boot.merge(mutation)] })
      invalid.each do |boots|
        write_json(described_class::LIVEPATCH_CONFIG_PATH, cfg.merge('acceptedBoots' => boots))
        expect_boot_refusal
      end
    end
  end

  it 'preserves canonical schema3 boot behavior with optional older-boot declarations' do
    %w[canonical published native].each do |state|
      with_accepted_boot do |cfg, sysfs|
        allow(File).to receive(:realpath).with(described_class::BOOTED_KERNEL_IMAGE_PATH).and_return(cfg.fetch('kernelImage'))
        FileUtils.cp(cfg.fetch('kernelNotes'), described_class::KERNEL_NOTES_PATH)
        if state != 'published'
          FileUtils.rm_rf(File.join(sysfs, 'lp_published_root'))
          FileUtils.rm_rf(File.join(described_class::MODULE_SYSFS, 'lp_published_root'))
          File.unlink(File.join(cfg.fetch('appliedMarkerDirectory'), 'lp_published_root.applied-at'))
          if state == 'canonical'
            write_livepatch_state(sysfs, 'livepatch_6_nfs_cancel')
            write_module_note('livepatch_6_nfs_cancel', 'canonical')
          end
        end
        collect
        expect(metric_values(registry.get(:kernel_protection_monitoring_success))).to eq(
          { { component: 'livepatch' } => 1.0 }
        )
        expect(metric_values(registry.get(:kernel_livepatch_required)).length).to eq(5)
        expect(Digest::SHA256).not_to have_received(:file).with(cfg.fetch('acceptedBoots').first.fetch('kernelImage'))
      end
    end
  end

  it 'reports the one exact observed published variant without a phantom canonical requirement' do
    with_livepatch_kernel_configs do |_booted, _running, _expected, sysfs|
      cfg = variant_config
      write_json(described_class::LIVEPATCH_CONFIG_PATH, cfg)
      FileUtils.rm_rf(File.join(sysfs, 'livepatch_6_nfs_cancel'))
      write_livepatch_state(sysfs, 'lp_published_root')
      write_module_note('lp_published_root', 'published')
      allow(File).to receive(:read).and_wrap_original do |original, path, *args|
        raise 'runtime Nix input is forbidden' if path.end_with?('.nix')

        original.call(path, *args)
      end
      allow(Open3).to receive(:capture3).and_call_original
      collect
      expect(Open3).not_to have_received(:capture3)
      labels = { module: 'lp_published_root', patch_version: '1' }
      expect(metric_values(registry.get(:kernel_livepatch_required))).to eq({ labels => 1.0 })
      expect(metric_values(registry.get(:kernel_livepatch_loaded))).to eq({ labels => 1.0 })
      expect(metric_values(registry.get(:kernel_protection_monitoring_success))).to eq(
        { { component: 'livepatch' } => 1.0 }
      )
    end
  end

  it 'retains canonical observation in the versioned variant schema' do
    with_livepatch_kernel_configs do
      write_json(described_class::LIVEPATCH_CONFIG_PATH, variant_config)
      write_module_note('livepatch_6_nfs_cancel', 'canonical')
      FileUtils.mkdir_p(File.join(described_class::MODULE_SYSFS, 'unrelated_driver'))
      collect
      expect(metric_values(registry.get(:kernel_livepatch_loaded))).to eq(
        { { module: 'livepatch_6_nfs_cancel', patch_version: '1' } => 1.0 }
      )
      expect(metric_values(registry.get(:kernel_protection_monitoring_success))).to eq(
        { { component: 'livepatch' } => 1.0 }
      )
    end
  end

  it 'refuses a module-only residue of the other exact accepted variant' do
    %w[canonical published].each do |active|
      with_livepatch_kernel_configs do |_booted, _running, _expected, sysfs|
        cfg = variant_config
        write_json(described_class::LIVEPATCH_CONFIG_PATH, cfg)
        FileUtils.rm_rf(File.join(sysfs, 'livepatch_6_nfs_cancel'))
        selected, residue = cfg.fetch('modules').first.fetch('acceptedVariants')
        selected, residue = residue, selected if active == 'published'
        write_livepatch_state(sysfs, selected.fetch('module'))
        write_module_note(selected.fetch('module'), active)
        collect
        expect(metric_values(registry.get(:kernel_livepatch_loaded)).values).to include(1.0)
        FileUtils.mkdir_p(File.join(described_class::MODULE_SYSFS, residue.fetch('module')))
        collect
        expect(metric_values(registry.get(:kernel_livepatch_loaded)).values).to all(eq(0.0))
        expect(metric_values(registry.get(:kernel_protection_monitoring_success))).to eq(
          { { component: 'livepatch' } => 0.0 }
        )
      end
    end
  end

  it 'refuses a module-only accepted instance with no livepatch state' do
    with_livepatch_kernel_configs do |_booted, _running, _expected, sysfs|
      write_json(described_class::LIVEPATCH_CONFIG_PATH, variant_config)
      FileUtils.rm_rf(File.join(sysfs, 'livepatch_6_nfs_cancel'))
      write_module_note('lp_published_root', 'published')
      cfg = JSON.parse(File.read(described_class::LIVEPATCH_CONFIG_PATH))
      File.unlink(File.join(cfg.fetch('appliedMarkerDirectory'), 'lp_published_root.applied-at'))
      collect
      expect(metric_values(registry.get(:kernel_livepatch_loaded)).values).to all(eq(0.0))
      expect(metric_values(registry.get(:kernel_protection_monitoring_success))).to eq(
        { { component: 'livepatch' } => 0.0 }
      )
    end
  end

  it 'counts dangling exact module entries as ambiguous residue' do
    with_livepatch_kernel_configs do
      cfg = variant_config
      write_json(described_class::LIVEPATCH_CONFIG_PATH, cfg)
      write_module_note('livepatch_6_nfs_cancel', 'canonical')
      collect
      expect(metric_values(registry.get(:kernel_livepatch_loaded)).values).to include(1.0)
      File.symlink('/absent-module', File.join(described_class::MODULE_SYSFS, 'lp_published_root'))
      collect
      expect(metric_values(registry.get(:kernel_livepatch_loaded)).values).to all(eq(0.0))
      expect(metric_values(registry.get(:kernel_protection_monitoring_success))).to eq(
        { { component: 'livepatch' } => 0.0 }
      )
    end
  end

  it 'refuses another variant marker including dangling symlinks' do
    %w[canonical published].product(%w[regular dangling]).each do |active, kind|
      with_livepatch_kernel_configs do |_booted, _running, _expected, sysfs|
        cfg = variant_config
        write_json(described_class::LIVEPATCH_CONFIG_PATH, cfg)
        FileUtils.rm_rf(File.join(sysfs, 'livepatch_6_nfs_cancel'))
        selected, residue = cfg.fetch('modules').first.fetch('acceptedVariants')
        selected, residue = residue, selected if active == 'published'
        write_livepatch_state(sysfs, selected.fetch('module'))
        write_module_note(selected.fetch('module'), active)
        collect
        expect(metric_values(registry.get(:kernel_livepatch_loaded)).values).to include(1.0)
        FileUtils.mkdir_p(cfg.fetch('appliedMarkerDirectory'))
        marker = File.join(cfg.fetch('appliedMarkerDirectory'), "#{residue.fetch('module')}.applied-at")
        if kind == 'regular'
          File.write(marker, 'retained marker')
        else
          File.symlink(File.join(cfg.fetch('appliedMarkerDirectory'), 'absent'), marker)
        end
        collect
        expect(metric_values(registry.get(:kernel_livepatch_loaded)).values).to all(eq(0.0))
        expect(metric_values(registry.get(:kernel_protection_monitoring_success))).to eq(
          { { component: 'livepatch' } => 0.0 }
        )
      end
    end
  end

  it 'refuses marker-only residue and unreadable marker observations' do
    %w[marker-only unreadable].each do |fault|
      with_livepatch_kernel_configs do |_booted, _running, _expected, sysfs|
        cfg = variant_config
        write_json(described_class::LIVEPATCH_CONFIG_PATH, cfg)
        FileUtils.mkdir_p(cfg.fetch('appliedMarkerDirectory'))
        marker = File.join(cfg.fetch('appliedMarkerDirectory'), 'lp_published_root.applied-at')
        if fault == 'marker-only'
          FileUtils.rm_rf(File.join(sysfs, 'livepatch_6_nfs_cancel'))
          File.write(marker, 'retained marker')
        else
          write_module_note('livepatch_6_nfs_cancel', 'canonical')
          allow(File).to receive(:lstat).and_call_original
          allow(File).to receive(:lstat).with(marker).and_raise(Errno::EACCES)
        end
        collect
        expect(metric_values(registry.get(:kernel_livepatch_loaded)).values).to all(eq(0.0))
        expect(metric_values(registry.get(:kernel_protection_monitoring_success))).to eq(
          { { component: 'livepatch' } => 0.0 }
        )
      end
    end
  end

  it 'refuses missing or invalid selected markers and invalid directory observations' do
    %w[missing symlink timestamp oversized unreadable-marker unreadable-directory invalid-directory].each do |fault|
      with_livepatch_kernel_configs do |_booted, _running, _expected, sysfs|
        cfg = variant_config
        write_json(described_class::LIVEPATCH_CONFIG_PATH, cfg)
        FileUtils.rm_rf(File.join(sysfs, 'livepatch_6_nfs_cancel'))
        write_livepatch_state(sysfs, 'lp_published_root')
        write_module_note('lp_published_root', 'published')
        collect
        expect(metric_values(registry.get(:kernel_livepatch_loaded)).values).to include(1.0)
        directory = cfg.fetch('appliedMarkerDirectory')
        marker = File.join(directory, 'lp_published_root.applied-at')
        case fault
        when 'missing' then File.unlink(marker)
        when 'symlink'
          File.unlink(marker)
          File.symlink('/absent-marker', marker)
        when 'timestamp' then File.write(marker, 'invalid timestamp')
        when 'oversized' then File.write(marker, '0' * 65)
        when 'unreadable-marker'
          allow(File).to receive(:open).and_call_original
          allow(File).to receive(:open).with(marker, anything).and_raise(Errno::EACCES)
        when 'unreadable-directory'
          allow(Dir).to receive(:children).and_call_original
          allow(Dir).to receive(:children).with(directory).and_raise(Errno::EACCES)
        when 'invalid-directory'
          FileUtils.rm_rf(directory)
          File.write(directory, 'not a directory')
        end
        collect
        expect(metric_values(registry.get(:kernel_livepatch_loaded)).values).to all(eq(0.0))
        expect(metric_values(registry.get(:kernel_protection_monitoring_success))).to eq(
          { { component: 'livepatch' } => 0.0 }
        )
      end
    end
  end

  it 'refuses unknown owned modules while ignoring stale unknown markers and temporary files' do
    with_livepatch_kernel_configs do
      cfg = variant_config
      write_json(described_class::LIVEPATCH_CONFIG_PATH, cfg)
      write_module_note('livepatch_6_nfs_cancel', 'canonical')
      directory = cfg.fetch('appliedMarkerDirectory')
      File.write(File.join(directory, 'same_ordinal_fake.applied-at'), 'stale')
      File.write(File.join(directory, 'unrelated.tmp'), 'not a marker')
      collect
      expect(metric_values(registry.get(:kernel_livepatch_loaded)).values).to include(1.0)
      expect(metric_values(registry.get(:kernel_protection_monitoring_success))).to eq(
        { { component: 'livepatch' } => 1.0 }
      )
      FileUtils.mkdir_p(File.join(described_class::MODULE_SYSFS, 'same_ordinal_fake'))
      collect
      expect(metric_values(registry.get(:kernel_livepatch_loaded)).values).to all(eq(0.0))
      expect(metric_values(registry.get(:kernel_protection_monitoring_success))).to eq(
        { { component: 'livepatch' } => 0.0 }
      )
    end
  end

  it 'requires a regular canonical marker without imposing the predecessor timestamp contract' do
    %w[missing symlink].each do |fault|
      with_livepatch_kernel_configs do
        cfg = variant_config
        write_json(described_class::LIVEPATCH_CONFIG_PATH, cfg)
        write_module_note('livepatch_6_nfs_cancel', 'canonical')
        marker = File.join(cfg.fetch('appliedMarkerDirectory'), 'livepatch_6_nfs_cancel.applied-at')
        File.write(marker, 'canonical marker contents are not a timestamp authority')
        collect
        expect(metric_values(registry.get(:kernel_livepatch_loaded)).values).to include(1.0)
        File.unlink(marker)
        File.symlink(cfg.fetch('kernelNotes'), marker) if fault == 'symlink'
        collect
        expect(metric_values(registry.get(:kernel_livepatch_loaded)).values).to all(eq(0.0))
        expect(metric_values(registry.get(:kernel_protection_monitoring_success))).to eq(
          { { component: 'livepatch' } => 0.0 }
        )
      end
    end
  end

  it 'allows an untouched native boot with no marker directory' do
    with_livepatch_kernel_configs do |_booted, _running, _expected, sysfs|
      write_json(described_class::LIVEPATCH_CONFIG_PATH, variant_config)
      FileUtils.rm_rf(sysfs)
      collect
      expect(metric_values(registry.get(:kernel_livepatch_loaded)).values).to all(eq(0.0))
      expect(metric_values(registry.get(:kernel_protection_monitoring_success))).to eq(
        { { component: 'livepatch' } => 1.0 }
      )
    end
  end

  it 'fails closed for duplicate, unknown, missing-note and malformed selected runtime states' do
    %w[two-variants unknown missing-note wrong-note replace missing-state].each do |fault|
      with_livepatch_kernel_configs do |_booted, _running, _expected, sysfs|
        write_json(described_class::LIVEPATCH_CONFIG_PATH, variant_config)
        write_module_note('livepatch_6_nfs_cancel', 'canonical')
        case fault
        when 'two-variants'
          write_livepatch_state(sysfs, 'lp_published_root')
          write_module_note('lp_published_root', 'published')
        when 'unknown'
          write_livepatch_state(sysfs, 'same_ordinal_fake')
        when 'missing-note'
          File.unlink(File.join(described_class::MODULE_SYSFS, 'livepatch_6_nfs_cancel/notes/.note.gnu.build-id'))
        when 'wrong-note'
          write_module_note('livepatch_6_nfs_cancel', 'wrong')
        when 'replace'
          File.write(File.join(sysfs, 'livepatch_6_nfs_cancel/replace'), "1\n")
        when 'missing-state'
          File.unlink(File.join(sysfs, 'livepatch_6_nfs_cancel/transition'))
        end
        collect
        expect(metric_values(registry.get(:kernel_livepatch_loaded)).values).to all(eq(0.0))
        expect(metric_values(registry.get(:kernel_protection_monitoring_success))).to eq(
          { { component: 'livepatch' } => 0.0 }
        )
      end
    end
  end

  it 'never drops new selected-stack requirements through a booted-generation fallback' do
    with_livepatch_kernel_configs do |booted|
      cfg = variant_config
      cfg['kernelImage'] = '/different-kernel'
      cfg['modules'] << cfg.fetch('modules').first.except('acceptedVariants').merge(
        'module' => 'next_required_member', 'patchVersion' => 2
      )
      write_json(described_class::LIVEPATCH_CONFIG_PATH, cfg)
      write_json(booted, { 'module' => 'old_requirement', 'patchVersion' => 1 })
      allow(File).to receive(:read).and_call_original
      collect
      expect(File).not_to have_received(:read).with(booted)
      expect(metric_values(registry.get(:kernel_livepatch_required)).keys).to contain_exactly(
        { module: 'livepatch_6_nfs_cancel', patch_version: '1' },
        { module: 'next_required_member', patch_version: '2' }
      )
      expect(metric_values(registry.get(:kernel_livepatch_loaded)).values).to all(eq(0.0))
      expect(metric_values(registry.get(:kernel_protection_monitoring_success))).to eq(
        { { component: 'livepatch' } => 0.0 }
      )
    end
  end

  it 'rejects malformed or ambiguous versioned compatibility metadata' do
    with_livepatch_kernel_configs do
      original = variant_config
      invalid = [
        original.merge('unexpected' => true),
        original.merge('schemaVersion' => 3.0),
        original.merge('kernelNotes' => nil),
        original.except('appliedMarkerDirectory'),
        original.merge('appliedMarkerDirectory' => 'relative'),
        original.merge('appliedMarkerDirectory' => '/'),
        original.merge('appliedMarkerDirectory' => '/run/../markers'),
        original.merge('appliedMarkerDirectory' => '/run//markers'),
        original.merge('appliedMarkerDirectory' => '/run/markers/'),
        original.merge('modules' => [original.fetch('modules').first.except('acceptedVariants').merge('module' => '../fake')]),
        original.merge('modules' => [original.fetch('modules').first.merge('patchVersion' => 2)]),
        original.merge('modules' => [original.fetch('modules').first.merge('acceptedVariants' => [])]),
        original.merge('modules' => [original.fetch('modules').first.merge('acceptedVariants' => [
                                                                             { 'module' => 'lp_published_root', 'buildIdHex' => '00' },
                                                                             { 'module' => 'lp_published_root', 'buildIdHex' => '00' }
                                                                           ])])
      ]
      invalid.each do |cfg|
        write_json(described_class::LIVEPATCH_CONFIG_PATH, cfg)
        collect
        expect(metric_values(registry.get(:kernel_protection_monitoring_success))).to eq(
          { { component: 'livepatch' } => 0.0 }
        )
        expect(metric_values(registry.get(:kernel_livepatch_loaded)).values).to all(eq(0.0))
      end
    end
  end

  it 'uses the actual observed variant in the rendered ordinary exporter test helper' do
    source = File.read(File.expand_path('../../../../../tests/suite/prometheus/exporters.nix', __dir__))
    helper_source = source[/      def livepatch_monitor_entries\n.*?(?=      def expect_livepatch_stack)/m]
    expect(helper_source).not_to be_nil
    helper = Object.new.extend(RSpec::Matchers)
    helper.instance_eval(helper_source)
    machine = instance_double(Class.new do
      def execute(_command); end
    end)
    helper.define_singleton_method(:machine) { machine }
    cfg = { 'schemaVersion' => 3, 'appliedMarkerDirectory' => '/manager-markers', 'modules' => [{ 'module' => 'canonical', 'patchVersion' => 1,
                                                                                                  'acceptedVariants' => [{ 'module' => 'canonical' }, { 'module' => 'published' }] }] }
    observed_paths = ['/sys/kernel/livepatch/published', '/sys/module/published', '/manager-markers/published.applied-at']
    allow(machine).to receive(:execute) do |command|
      case command
      when %r{cat /etc/vpsadminos/livepatch-monitor.json} then [0, JSON.generate(cfg)]
      else
        probes = command.split(' || ').map { |part| Shellwords.split(part) }
        expect(probes.map { |probe| probe.take(2) }.uniq).to eq([%w[test -e], %w[test -L]])
        [probes.any? { |probe| observed_paths.include?(probe.fetch(2)) } ? 0 : 1, '']
      end
    end
    expect(helper.livepatch_monitor_entries).to eq([{ module: 'published', patch_version: '1' }])
    ['/sys/module/canonical', '/manager-markers/canonical.applied-at'].each do |residue|
      observed_paths << residue
      expect { helper.livepatch_monitor_entries }.to raise_error(RSpec::Expectations::ExpectationNotMetError)
      observed_paths.delete(residue)
    end
  end

  it 'monitors the current variant only when its exact boot notes match' do
    with_livepatch_kernel_configs do
      collect

      expect(metric_values(registry.get(:kernel_livepatch_loaded))).to eq(
        { { module: 'livepatch_6_nfs_cancel', patch_version: '6' } => 1.0 }
      )
      expect(metric_values(registry.get(:kernel_livepatch_transition))).to eq(
        { { module: 'livepatch_6_nfs_cancel', patch_version: '6' } => 0.0 }
      )
    end
  end

  it 'prefers plural metadata and exports every required module with stable labels' do
    with_livepatch_kernel_configs do |_booted, _running, _expected, sysfs|
      cfg = JSON.parse(File.read(described_class::LIVEPATCH_CONFIG_PATH))
      cfg.merge!(
        'schemaVersion' => 2,
        'module' => 'ignored_scalar',
        'patchVersion' => 99,
        'modules' => [
          { 'module' => 'livepatch_6_nfs_cancel', 'patchVersion' => 1, 'patches' => ['nfs'] },
          { 'module' => 'livepatch_6_followup', 'patchVersion' => 2, 'patches' => ['followup'] },
          { 'module' => 'livepatch_6_missing', 'patchVersion' => 3, 'patches' => ['missing'] }
        ]
      )
      write_json(described_class::LIVEPATCH_CONFIG_PATH, cfg)
      write_livepatch_state(sysfs, 'livepatch_6_followup', transition: 1)
      write_livepatch_state(sysfs, 'external_livepatch', enabled: 0)

      collect

      expected_labels = [
        { module: 'livepatch_6_nfs_cancel', patch_version: '1' },
        { module: 'livepatch_6_followup', patch_version: '2' },
        { module: 'livepatch_6_missing', patch_version: '3' }
      ]
      required = metric_values(registry.get(:kernel_livepatch_required))
      loaded = metric_values(registry.get(:kernel_livepatch_loaded))
      transition = metric_values(registry.get(:kernel_livepatch_transition))

      expect(required).to eq(expected_labels.to_h { |labels| [labels, 1.0] })
      expect(loaded).to eq(
        {
          expected_labels[0] => 1.0,
          expected_labels[1] => 0.0,
          expected_labels[2] => 0.0,
          { module: 'external_livepatch', patch_version: '' } => 0.0
        }
      )
      expect(transition).to eq(
        {
          expected_labels[0] => 0.0,
          expected_labels[1] => 1.0,
          expected_labels[2] => 0.0,
          { module: 'external_livepatch', patch_version: '' } => 0.0
        }
      )
      expect(loaded.keys).to match_array(transition.keys)
      expect(required.keys).to match_array(expected_labels)
      expect(metric_values(registry.get(:kernel_protection_monitoring_success))).to eq(
        { { component: 'livepatch' } => 1.0 }
      )
    end
  end

  it 'monitors the booted generation after an OS switch before reboot' do
    with_livepatch_kernel_configs do |booted, running, _expected, sysfs|
      File.binwrite(running, "old-kernel\x00notes")
      write_json(booted, { 'module' => 'livepatch_6', 'patchVersion' => 6 })
      write_livepatch_state(sysfs, 'livepatch_6')
      collect

      expect(metric_values(registry.get(:kernel_livepatch_loaded))).to eq(
        {
          { module: 'livepatch_6', patch_version: '6' } => 1.0,
          { module: 'livepatch_6_nfs_cancel', patch_version: '' } => 1.0
        }
      )
      expect(metric_values(registry.get(:kernel_livepatch_transition))).to eq(
        {
          { module: 'livepatch_6', patch_version: '6' } => 0.0,
          { module: 'livepatch_6_nfs_cancel', patch_version: '' } => 0.0
        }
      )
      expect(metric_values(registry.get(:kernel_protection_monitoring_success))).to eq(
        { { component: 'livepatch' } => 1.0 }
      )
    end
  end

  it 'accepts plural booted metadata after a scalar current generation mismatch' do
    with_livepatch_kernel_configs do |booted, running, _expected, sysfs|
      File.binwrite(running, "old-kernel\x00notes")
      write_json(
        booted,
        {
          'schemaVersion' => 2,
          'modules' => [
            { 'module' => 'livepatch_6', 'patchVersion' => 6, 'patches' => ['nfs'] }
          ]
        }
      )
      write_livepatch_state(sysfs, 'livepatch_6')
      collect

      expect(metric_values(registry.get(:kernel_livepatch_loaded))).to eq(
        {
          { module: 'livepatch_6', patch_version: '6' } => 1.0,
          { module: 'livepatch_6_nfs_cancel', patch_version: '' } => 1.0
        }
      )
    end
  end

  it 'accepts scalar booted metadata after a plural current generation mismatch' do
    with_livepatch_kernel_configs do |booted, running, _expected, sysfs|
      cfg = JSON.parse(File.read(described_class::LIVEPATCH_CONFIG_PATH))
      cfg.delete('module')
      cfg.delete('patchVersion')
      cfg.merge!(
        'schemaVersion' => 2,
        'modules' => [
          { 'module' => 'livepatch_6_nfs_cancel', 'patchVersion' => 1, 'patches' => ['nfs'] }
        ]
      )
      write_json(described_class::LIVEPATCH_CONFIG_PATH, cfg)
      File.binwrite(running, "old-kernel\x00notes")
      write_json(booted, { 'module' => 'livepatch_6', 'patchVersion' => 6 })
      write_livepatch_state(sysfs, 'livepatch_6')

      collect

      expect(metric_values(registry.get(:kernel_livepatch_loaded))).to eq(
        {
          { module: 'livepatch_6', patch_version: '6' } => 1.0,
          { module: 'livepatch_6_nfs_cancel', patch_version: '' } => 1.0
        }
      )
    end
  end

  it 'rejects malformed plural metadata without partial module metrics' do
    with_livepatch_kernel_configs do
      cfg = JSON.parse(File.read(described_class::LIVEPATCH_CONFIG_PATH))
      valid_entry = { 'module' => 'livepatch_6', 'patchVersion' => 1, 'patches' => [] }
      invalid_lists = [
        { 'modules' => [valid_entry] },
        { 'schemaVersion' => '2', 'modules' => [] },
        { 'schemaVersion' => 2.0, 'modules' => [valid_entry] },
        { 'schemaVersion' => 2, 'modules' => [] },
        { 'schemaVersion' => 2, 'modules' => 'livepatch_6' },
        { 'schemaVersion' => 2, 'modules' => [nil] },
        { 'schemaVersion' => 2, 'modules' => [{ 'patchVersion' => 1, 'patches' => [] }] },
        { 'schemaVersion' => 2, 'modules' => [{ 'module' => '', 'patchVersion' => 1, 'patches' => [] }] },
        { 'schemaVersion' => 2, 'modules' => [{ 'module' => 'livepatch_6', 'patches' => [] }] },
        {
          'schemaVersion' => 2,
          'modules' => [{ 'module' => 'livepatch_6', 'patchVersion' => '1', 'patches' => [] }]
        },
        { 'schemaVersion' => 2, 'modules' => [{ 'module' => 'livepatch_6', 'patchVersion' => 0, 'patches' => [] }] },
        {
          'schemaVersion' => 2,
          'modules' => [{ 'module' => 'livepatch_6', 'patchVersion' => 1, 'patches' => 'nfs' }]
        },
        { 'schemaVersion' => 2, 'modules' => [{ 'module' => 'livepatch_6', 'patchVersion' => 1 }] }
      ]

      invalid_lists.each do |invalid|
        write_json(described_class::LIVEPATCH_CONFIG_PATH, cfg.merge(invalid))
        collect

        expect(metric_values(registry.get(:kernel_livepatch_required))).to be_empty
        expect(metric_values(registry.get(:kernel_livepatch_loaded))).to eq(
          { { module: 'livepatch_6_nfs_cancel', patch_version: '' } => 1.0 }
        )
        expect(metric_values(registry.get(:kernel_livepatch_transition))).to eq(
          { { module: 'livepatch_6_nfs_cancel', patch_version: '' } => 0.0 }
        )
        expect(metric_values(registry.get(:kernel_protection_monitoring_success))).to eq(
          { { component: 'livepatch' } => 0.0 }
        )
      end
    end
  end

  it 'rejects duplicate plural module identities without partial metrics' do
    with_livepatch_kernel_configs do
      cfg = JSON.parse(File.read(described_class::LIVEPATCH_CONFIG_PATH))
      cfg.merge!(
        'schemaVersion' => 2,
        'modules' => [
          { 'module' => 'livepatch_6', 'patchVersion' => 1, 'patches' => [] },
          { 'module' => 'livepatch_6', 'patchVersion' => 2, 'patches' => [] }
        ]
      )
      write_json(described_class::LIVEPATCH_CONFIG_PATH, cfg)

      collect

      expect(metric_values(registry.get(:kernel_livepatch_required))).to be_empty
      expect(metric_values(registry.get(:kernel_livepatch_loaded))).to eq(
        { { module: 'livepatch_6_nfs_cancel', patch_version: '' } => 1.0 }
      )
      expect(metric_values(registry.get(:kernel_livepatch_transition))).to eq(
        { { module: 'livepatch_6_nfs_cancel', patch_version: '' } => 0.0 }
      )
      expect(metric_values(registry.get(:kernel_protection_monitoring_success))).to eq(
        { { component: 'livepatch' } => 0.0 }
      )
    end
  end

  it 'fails monitoring when neither generation matches the running kernel' do
    with_livepatch_kernel_configs do |booted, running, expected|
      File.binwrite(running, "unknown-kernel\x00notes")
      write_json(booted, { 'module' => 'livepatch_6', 'patchVersion' => 6, 'kernelNotes' => expected })
      collect

      expect(metric_values(registry.get(:kernel_livepatch_required))).to be_empty
      expect(metric_values(registry.get(:kernel_livepatch_loaded))).to eq(
        { { module: 'livepatch_6_nfs_cancel', patch_version: '' } => 1.0 }
      )
      expect(metric_values(registry.get(:kernel_livepatch_transition))).to eq(
        { { module: 'livepatch_6_nfs_cancel', patch_version: '' } => 0.0 }
      )
      expect(metric_values(registry.get(:kernel_protection_monitoring_success))).to eq(
        { { component: 'livepatch' } => 0.0 }
      )
    end
  end

  it 'does not accept identical legacy notes for a different boot image' do
    with_livepatch_kernel_configs do |booted, _running, _expected, sysfs|
      cfg = JSON.parse(File.read(described_class::LIVEPATCH_CONFIG_PATH))
      cfg['kernelImage'] = '/different-kernel-image'
      write_json(described_class::LIVEPATCH_CONFIG_PATH, cfg)
      write_json(booted, { 'module' => 'livepatch_6', 'patchVersion' => 6 })
      write_livepatch_state(sysfs, 'livepatch_6')
      collect

      expect(metric_values(registry.get(:kernel_livepatch_loaded))).to eq(
        {
          { module: 'livepatch_6', patch_version: '6' } => 1.0,
          { module: 'livepatch_6_nfs_cancel', patch_version: '' } => 1.0
        }
      )
    end
  end

  it 'fails monitoring if the boot image cannot be identified' do
    with_livepatch_kernel_configs do
      File.unlink(described_class::BOOTED_KERNEL_IMAGE_PATH)
      collect

      expect(metric_values(registry.get(:kernel_protection_monitoring_success))).to eq(
        { { component: 'livepatch' } => 0.0 }
      )
    end
  end

  it 'does not consider empty kernel notes an identity match' do
    with_livepatch_kernel_configs do |_booted, running, expected|
      File.binwrite(running, '')
      File.binwrite(expected, '')
      collect

      expect(metric_values(registry.get(:kernel_protection_monitoring_success))).to eq(
        { { component: 'livepatch' } => 0.0 }
      )
    end
  end

  it 'exports kernel livepatch status from sysfs' do
    with_tmpdir do |dir|
      livepatch_config = File.join(dir, 'livepatch.json')
      livepatch_sysfs = File.join(dir, 'sys', 'kernel', 'livepatch')
      module_dir = File.join(livepatch_sysfs, 'livepatch_2')
      labels = { module: 'livepatch_2', patch_version: '2' }

      stub_const("#{described_class}::EBPF_CONFIG_PATH", File.join(dir, 'missing-ebpf.json'))
      stub_const("#{described_class}::LIVEPATCH_CONFIG_PATH", livepatch_config)
      stub_const("#{described_class}::LIVEPATCH_SYSFS", livepatch_sysfs)

      write_json(livepatch_config, { 'module' => 'livepatch_2', 'patchVersion' => 2 })
      FileUtils.mkdir_p(module_dir)
      File.write(File.join(module_dir, 'enabled'), "1\n")
      File.write(File.join(module_dir, 'transition'), "0\n")

      collect

      expect(metric_values(registry.get(:kernel_livepatch_required))).to eq(
        { labels => 1.0 }
      )
      expect(metric_values(registry.get(:kernel_livepatch_loaded))).to eq(
        { labels => 1.0 }
      )
      expect(metric_values(registry.get(:kernel_livepatch_transition))).to eq(
        { labels => 0.0 }
      )
      expect(metric_values(registry.get(:kernel_protection_monitoring_success))).to eq(
        { { component: 'livepatch' } => 1.0 }
      )

      File.write(File.join(module_dir, 'transition'), "1\n")
      collect

      expect(metric_values(registry.get(:kernel_livepatch_loaded))).to eq(
        { labels => 0.0 }
      )
      expect(metric_values(registry.get(:kernel_livepatch_transition))).to eq(
        { labels => 1.0 }
      )
    end
  end

  it 'reports required modules missing from sysfs as unloaded and stable' do
    with_livepatch_kernel_configs do |_booted, _running, _expected, sysfs|
      FileUtils.rm_rf(File.join(sysfs, 'livepatch_6_nfs_cancel'))

      collect

      labels = { module: 'livepatch_6_nfs_cancel', patch_version: '6' }
      expect(metric_values(registry.get(:kernel_livepatch_required))).to eq({ labels => 1.0 })
      expect(metric_values(registry.get(:kernel_livepatch_loaded))).to eq({ labels => 0.0 })
      expect(metric_values(registry.get(:kernel_livepatch_transition))).to eq({ labels => 0.0 })
      expect(metric_values(registry.get(:kernel_protection_monitoring_success))).to eq(
        { { component: 'livepatch' } => 1.0 }
      )
    end
  end

  it 'fails monitoring without inventing state for invalid sysfs booleans' do
    with_livepatch_kernel_configs do |_booted, _running, _expected, sysfs|
      module_dir = File.join(sysfs, 'livepatch_6_nfs_cancel')
      File.write(File.join(module_dir, 'transition'), "pending\n")

      collect

      labels = { module: 'livepatch_6_nfs_cancel', patch_version: '6' }
      expect(metric_values(registry.get(:kernel_livepatch_required))).to eq({ labels => 1.0 })
      expect(metric_values(registry.get(:kernel_livepatch_loaded))).to be_empty
      expect(metric_values(registry.get(:kernel_livepatch_transition))).to be_empty
      expect(metric_values(registry.get(:kernel_protection_monitoring_success))).to eq(
        { { component: 'livepatch' } => 0.0 }
      )
    end
  end

  it 'fails monitoring without inventing state for unreadable sysfs entries' do
    with_livepatch_kernel_configs do |_booted, _running, _expected, sysfs|
      module_dir = File.join(sysfs, 'livepatch_6_nfs_cancel')
      File.unlink(File.join(module_dir, 'enabled'))

      collect

      labels = { module: 'livepatch_6_nfs_cancel', patch_version: '6' }
      expect(metric_values(registry.get(:kernel_livepatch_required))).to eq({ labels => 1.0 })
      expect(metric_values(registry.get(:kernel_livepatch_loaded))).to be_empty
      expect(metric_values(registry.get(:kernel_livepatch_transition))).to be_empty
      expect(metric_values(registry.get(:kernel_protection_monitoring_success))).to eq(
        { { component: 'livepatch' } => 0.0 }
      )
    end
  end
end
