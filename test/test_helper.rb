begin
  require File.expand_path('../../../test/test_helper', __dir__)
rescue LoadError
  begin
    require File.expand_path('../../../../test/test_helper', __dir__)
  rescue LoadError => e
    warn 'Redmine test_helper is unavailable. Run this plugin suite from a Redmine tree.'
    raise e
  end
end

require 'minitest/mock'
