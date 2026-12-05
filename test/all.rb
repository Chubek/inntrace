require 'rbconfig'

%w[check.rb trace_check.rb competitor_fixture_check.rb].each do |script|
  abort "#{script} failed" unless system(RbConfig.ruby, File.join(__dir__, script))
end
