# frozen_string_literal: true

require 'digest'
require 'fileutils'
require 'json'
require 'open3'

source, target, netlinkrb = ARGV
raise 'usage: prepare-variants.rb SOURCE EMPTY_PACKET NETLINKRB_SOURCE' unless source && target && netlinkrb
raise 'packet already exists' if File.exist?(target)

def tree_manifest(root)
  Dir.chdir(root) do
    Dir.glob('**/*', File::FNM_DOTMATCH).sort.reject { |path| File.directory?(path) }.to_h do |path|
      value = File.symlink?(path) ? ['symlink', File.readlink(path)] : ['file', Digest::SHA256.file(path).hexdigest, File.stat(path).mode & 0o111]
      [path, value]
    end
  end
end

def changed_files(left, right)
  (left.keys | right.keys).reject { |path| left[path] == right[path] }.sort
end

source = File.realpath(source)
FileUtils.mkdir_p(target)
files, status = Open3.capture2('git', '-C', source, 'ls-files', '-z')
raise 'git ls-files failed' unless status.success?

baseline = File.join(target, 'baseline')
files.split("\0").each do |relative|
  raise "unsafe tracked path: #{relative}" if relative.start_with?('/') || relative.split('/').include?('..')

  destination = File.join(baseline, relative)
  FileUtils.mkdir_p(File.dirname(destination))
  FileUtils.copy_entry(File.join(source, relative), destination)
end

variants = {}
{
  'gem-change' => ['osctld/lib/osctld.rb', "# source-isolation gem control\n", ['osctld']],
  'shared-change' => ['.ruby-version', "\n", %w[osctld osctl-oomd]]
}.each do |name, (file, change, restart)|
  directory = File.join(target, name)
  FileUtils.cp_r(baseline, directory)
  File.open(File.join(directory, file), 'a') { |stream| stream.write(change) }
  variants[name] = { source: directory, restart: restart, affected: ['osctld'], unaffected: name == 'gem-change' ? ['svctl'] : [] }
end

dependency = File.join(target, 'netlinkrb')
FileUtils.cp_r(netlinkrb, dependency)
FileUtils.chmod_R('u+w', dependency)
File.open(File.join(dependency, 'lib/linux/constants.rb'), 'a') { |stream| stream.puts('# source-isolation dependency control') }
variants['dependency-change'] = {
  source: baseline, netlinkrb: dependency, restart: ['osctld'], affected: ['osctld'], unaffected: ['svctl']
}
baseline_manifest = tree_manifest(baseline)
deltas = variants.except('dependency-change').to_h do |name, variant|
  changed = changed_files(baseline_manifest, tree_manifest(variant.fetch(:source)))
  expected = name == 'gem-change' ? ['osctld/lib/osctld.rb'] : ['.ruby-version']
  raise "unexpected #{name} changes: #{changed.inspect}" unless changed == expected

  [name, changed]
end
dependency_changes = changed_files(tree_manifest(netlinkrb), tree_manifest(dependency))
raise "unexpected dependency changes: #{dependency_changes.inspect}" unless dependency_changes == ['lib/linux/constants.rb']

deltas['dependency-change'] = dependency_changes
File.write(File.join(target, 'deltas.json'), "#{JSON.pretty_generate(deltas)}\n")
source_hashes = {
  baseline: baseline_manifest,
  dependency: tree_manifest(netlinkrb),
  base: Open3.capture2('git', '-C', source, 'rev-parse', 'HEAD').first.strip,
  lock: Digest::SHA256.file(File.join(source, 'flake.lock')).hexdigest
}
File.write(File.join(target, 'source-hashes.json'), "#{JSON.pretty_generate(source_hashes)}\n")
File.write(File.join(target, 'variants.json'), "#{JSON.pretty_generate(variants)}\n")
puts JSON.generate({ baseline: baseline, variants: File.join(target, 'variants.json') })
