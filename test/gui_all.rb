# Runs every GUI worker check that is present plus the existing project suite.
# The aggregator itself does not load Glimmer or LibUI.
require 'rbconfig'

ROOT = File.expand_path('..', __dir__)

worker_checks = %w[
  gui_worker1_check.rb
  gui_worker2_check.rb
  gui_worker3_check.rb
  gui_worker4_check.rb
  gui_worker5_check.rb
]

worker_checks.each do |script|
  path = File.join(__dir__, script)
  unless File.file?(path)
    puts "Skipping #{script} (not present yet)"
    next
  end
  puts "Running #{script}"
  abort "#{script} failed" unless system(RbConfig.ruby, path, chdir: ROOT)
end

integration = File.join(__dir__, 'gui_integration_check.rb')
if File.file?(integration)
  puts 'Running gui_integration_check.rb'
  abort 'gui_integration_check.rb failed' unless system(RbConfig.ruby, integration, chdir: ROOT)
end

puts 'Running existing test/all.rb'
abort 'test/all.rb failed' unless system(RbConfig.ruby, File.join(__dir__, 'all.rb'), chdir: ROOT)

puts 'All GUI checks passed'
