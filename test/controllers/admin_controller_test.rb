require "test_helper"

class AdminControllerTest < ActionController::TestCase
  fixtures :users

  def setup_action_mailer
    ActionMailer::Base.delivery_method = :test
    ActionMailer::Base.perform_deliveries = true
    ActionMailer::Base.deliveries = []
  end

  def test_index
    get :index, session: core_session_for(1)
    assert_response :success
  end

  def test_admin_user_edit_requires_the_operator_boundary
    get :edit_user, session: core_session_for(1)
    assert_response :success

    level = User.find(1).level
    post :edit_user, params: { user: { name: "admin", level: 10 } }, session: core_session_for(1)
    assert_response :forbidden
    assert_equal level, User.find(1).level
  end

  def test_legacy_admin_password_reset_is_retired
    admin = User.find(1)
    old_password_hash = admin.password_hash

    get :reset_password, params: { name: "admin" }, session: core_session_for(1)
    assert_response :gone

    post :reset_password, params: { user: { name: "admin" } }, session: core_session_for(1)
    assert_response :gone
    assert_equal old_password_hash, admin.reload.password_hash
  end
end
