require 'rbconfig'

%w[check.rb trace_check.rb].each do |script|
  abort "#{script} failed" unless system(RbConfig.ruby, File.join(__dir__, script))
end
