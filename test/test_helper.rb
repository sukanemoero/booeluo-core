ENV["RAILS_ENV"] = "test"

require File.expand_path("../../config/environment", __FILE__)
require "rails/test_help"
require "minitest/spec"

class ActiveSupport::TestCase
  # Setup all fixtures in test/fixtures/*.(yml|csv) for all tests in alphabetical order.
  #
  # Note: You'll currently still have to declare fixtures explicitly in integration tests
  # -- they do not yet inherit this setting
  fixtures :all

  def upload_file(path)
    t = Tempfile.new File.basename(path)
    FileUtils.copy_entry File.open(path, "rb"), t
    t.rewind
    t
  end

  # Controller fixtures exercise the real Core session lookup. Legacy
  # session[:user_id] is deliberately ignored by production code.
  def core_session_for(user_id)
    user = User.find(user_id)
    Core::Account.find_or_create_by!(user_id: user.id) { |account| account.state = "active" }
    { core_token: Core::Session.issue!(user) }
  end

  setup :clear_cache
  setup :reset_thread_variables

  private

  def clear_cache
    Rails.cache.clear
  end

  def reset_thread_variables
    %w[danbooru-user danbooru-user_id versioning_history].each do |x|
      Thread.current[x] = nil
    end
  end
end
