require "test_helper"

class UserControllerTest < ActionController::TestCase
  fixtures :users, :table_data

  def setup_action_mailer
    ActionMailer::Base.delivery_method = :test
    ActionMailer::Base.perform_deliveries = true
    ActionMailer::Base.deliveries = []
  end

  def create_user(name, params = {})
    user = User.new({ password: "zugzug1", password_confirmation: "zugzug1", email: "a@b.net" }.merge(params))
    user.name = name
    user.level = CONFIG["user_levels"]["Member"]
    user.save
    user
  end

  def test_show
    get :show, params: { id: 1 }, session: core_session_for(1)
    assert_response :success
  end

  def test_invites
    setup_action_mailer

    member = User.find(4)

    # Should fail
    post :invites, params: { member: { name: "member", level: 33 } }, session: core_session_for(2)
    member.reload
    assert_equal(CONFIG["user_levels"]["Member"], member.level)

    # Should fail
    mod = User.find(2)
    mod.invite_count = 10
    mod.save
    ur = UserRecord.create(user_id: 4, is_positive: false, body: "bad", reported_by: 1)
    post :invites, params: { member: { name: "member", level: 33 } }, session: core_session_for(2)
    member.reload
    assert_equal(CONFIG["user_levels"]["Member"], member.level)

    ur.destroy

    # Should succeed
    post :invites, params: { member: { name: "member", level: 50 } }, session: core_session_for(2)
    member.reload
    assert_equal(CONFIG["user_levels"]["Contributor"], member.level)
  end

  def test_home
    get :home
    assert_response :success

    get :home, session: core_session_for(1)
    assert_response :success
  end

  def test_index
    get :index
    assert_response :success

    # TODO: more parameters
  end

  def test_legacy_authentication_rejects_valid_and_invalid_passwords
    create_user("bob")

    get :login
    assert_response :success

    %w[zugzug1 zugzug2].each do |password|
      post :authenticate, params: { user: { name: "bob", password: password } }
      assert_response :gone
      assert_nil session[:core_token]
    end
  end

  def test_legacy_signup_is_retired
    get :signup
    assert_response :gone

    assert_no_difference "User.count" do
      post :create, params: { user: { name: "mog", email: "mog@example.invalid",
        password: "zugzug1", password_confirmation: "zugzug1" } }
    end
    assert_response :gone
  end

  def test_update
    get :edit, session: core_session_for(4)
    assert_response :success

    original_invite_count = User.find(4).invite_count
    post :update, params: { user: { invite_count: original_invite_count + 2 } }, session: core_session_for(4)
    assert_equal(original_invite_count, User.find(4).invite_count)

    post :update, params: { user: { receive_dmails: true } }, session: core_session_for(4)
    assert_equal(true, User.find(4).receive_dmails?)
  end

  def test_legacy_reset_does_not_change_the_password_hash
    old_password_hash = User.find(1).password_hash

    get :reset_password
    assert_response :gone

    post :reset_password, params: { user: { name: "admin", email: "admin@danbooru.com" } }
    assert_response :gone
    assert_equal old_password_hash, User.find(1).password_hash
  end

  def test_block
    setup_action_mailer

    get :block, params: { id: 4 }, session: core_session_for(1)
    assert_response :success

    post :block, params: { id: 4, ban: { reason: "bad", duration: 5 } }, session: core_session_for(1)
    banned = User.find(4)
    assert_equal(CONFIG["user_levels"]["Blocked"], banned.level)

    post :unblock, params: { user: { "4" => "1" } }, session: core_session_for(1)
    banned.reload
    assert_equal(CONFIG["user_levels"]["Member"], banned.level)
  end

  def test_show_blocked_users
    setup_action_mailer

    get :show_blocked_users, session: core_session_for(1)
    assert_response :success
  end
end
