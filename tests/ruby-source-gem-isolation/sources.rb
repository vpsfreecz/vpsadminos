# frozen_string_literal: true

require 'json'
require 'rubygems'

sources = JSON.parse(File.read(ARGV.fetch(0)))
sources.each do |name, source|
  root = source.fetch('root')
  gem_directory = File.join(root, source.fetch('gemDir'))
  expected = source.fetch('files').sort
  actual = Dir.chdir(gem_directory) { Dir.glob('**/*', File::FNM_DOTMATCH).reject { |path| %w[. ..].include?(path) }.sort }
  raise "#{name}: incomplete subtree" unless actual == expected
  raise "#{name}: missing shared Ruby version" unless File.file?(File.join(root, '.ruby-version'))
  raise "#{name}: unrelated source leaked" if File.exist?(File.join(root, 'docs'))

  spec = Dir.chdir(gem_directory) { Gem::Specification.load("#{name}.gemspec") }
  raise "#{name}: gemspec did not load" unless spec

  missing = spec.files.reject { |file| File.file?(File.join(gem_directory, file)) }
  raise "#{name}: missing packaged inputs: #{missing.inspect}" unless missing.empty?

  puts "#{name}: #{actual.length} subtree entries, #{spec.files.length} packaged files"
end
