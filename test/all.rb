require 'rbconfig'

%w[check.rb trace_check.rb competitor_fixture_check.rb].each do |script|
  abort "#{script} failed" unless system(RbConfig.ruby, File.join(__dir__, script))
end

abort 'config_check.py failed' unless system('python3', File.join(__dir__, 'config_check.py'))
abort 'browser_launcher_check.sh failed' unless system('sh', File.join(__dir__, 'browser_launcher_check.sh'))
