# frozen_string_literal: true

require 'fileutils'
require 'json'
require 'tmpdir'

require ARGV.fetch(0)

manifest = JSON.parse(File.read(ARGV.fetch(1)))

# Only build temporary service maps and ask the production classifier. Never
# initialize its host-facing configuration or invoke a service operation.
def service_map(directory, services)
  services.to_h do |name, service|
    run = service.fetch('run')
    raise "unrealized run script: #{run}" unless File.file?(run)

    parent = File.join(directory, 'runit', 'services', name)
    FileUtils.mkdir_p(parent)
    File.symlink(run, File.join(parent, 'run'))
    instance = Services::Service.new(name, directory, service.fetch('config'), { dry_run: true })
    raise "wrong resolved run path for #{name}" unless instance.run_path == File.realpath(run)

    [name, instance]
  end
end

Dir.mktmpdir('ruby-source-isolation-') do |directory|
  baseline = manifest.fetch('baseline')
  old_services = service_map(File.join(directory, 'baseline'), baseline.fetch('services'))

  manifest.fetch('comparisons').each do |name, comparison|
    new_services = service_map(File.join(directory, name), comparison.fetch('services'))
    classifier = Services.allocate
    classifier.instance_variable_set(:@old_services, old_services)
    classifier.instance_variable_set(:@new_services, new_services)
    restarts = classifier.restart.map(&:name).sort
    expected = comparison.fetch('restart').sort
    raise "#{name}: restart #{restarts.inspect}, expected #{expected.inspect}" unless restarts == expected

    puts "#{name}: restart=#{restarts.inspect}"
    new_services.each do |service_name, service|
      puts "  #{service_name}: #{service.run_path} triggers=#{service.restart_triggers.inspect}"
    end
  end
end
