redmine_root = ENV['REDMINE_ROOT'].to_s.strip
redmine_helper = unless redmine_root.empty?
                   File.expand_path('test/test_helper.rb', redmine_root)
                 end

unless redmine_helper && File.file?(redmine_helper)
  [
    File.expand_path('../../../test/test_helper.rb', __dir__),
    File.expand_path('../../../../test/test_helper.rb', __dir__)
  ].each do |candidate|
    redmine_helper = candidate if File.file?(candidate)
  end
end

if redmine_helper && File.file?(redmine_helper)
  require redmine_helper
else
  require File.expand_path('standalone_helper', __dir__)
end

require 'minitest/mock'
