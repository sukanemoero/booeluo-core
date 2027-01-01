require "tempfile"

# Reuse the signed bearer and isolated ingestion fixtures.
class CoreMediaV12Acceptance < Minitest::Test
  def personal_request(method, path, body = nil, subject: "media-sub", scope: nil)
    token = api_token(scope || (method == :get ? "core.library.read" : "core.library.write"), subject: subject)
    headers = { "HTTP_AUTHORIZATION" => "Bearer #{token}" }
    headers.merge!("CONTENT_TYPE" => "application/json", input: JSON.generate(body)) if body
    @http.public_send(method, "https://core.invalid/core/v1#{path}", headers)
  end

  def test_build_metadata_accepts_only_complete_commit_ids
    Tempfile.create("core-build") do |file|
      ["a" * 40, "b" * 64, "dev", "f" * 65, ""].each do |value|
        File.binwrite(file.path, value)
        actual = Core::PreferencesController.build_commit(file.path)
        if [40, 64].include?(value.size)
          assert_equal value, actual
        else
          assert_nil actual
        end
      end
    end
  end

  def test_personal_preferences_are_scoped_and_versioned
    path = "/me/preferences"
    Core::AccountOperator.new(operator_ref: "synthetic", evidence_ref: "media:other")
      .provision!(name: "profile_other", issuer: @issuer, subject: "profile-other")
    initial = JSON.parse(personal_request(:get, path).body)
    assert_equal 1, initial.fetch("generation")
    body = { generation: 1, changes: { theme: "dark", display_name: "Eluo", density: "technical" } }
    assert_equal 401, personal_request(:post, path, body, scope: "core.library.read").status
    saved = personal_request(:post, path, body)
    assert_equal 200, saved.status, saved.body
    assert_equal 409, personal_request(:post, path, body).status
    assert_equal initial, JSON.parse(personal_request(:get, path, subject: "profile-other").body)
    [{ user_id: 2 }, { display_name: " " }, { theme: "red" }, { avatar_post_id: "https://example.invalid" }].each do |changes|
      assert_equal 422, personal_request(:post, path, { generation: 2, changes: changes }).status
    end
    response = personal_request(:post, path, { generation: 2, changes: { rating_display: "conceal_unrated" } })
    assert_equal "dark", JSON.parse(response.body).fetch("theme")
    assert_equal "Eluo", JSON.parse(personal_request(:get, path).body).fetch("display_name")
    assert_equal "media_owner", @user.reload.name
    assert_equal({ "component" => "core", "version" => nil, "channel" => nil, "built_at" => nil, "commit" => nil },
      JSON.parse(personal_request(:get, "/build-info").body))
  end

  def test_avatar_requires_a_visible_safe_verified_post_on_every_read
    upload = @http.post("https://core.invalid/core/v1/ingestions",
      "HTTP_AUTHORIZATION" => "Bearer #{api_token('core.uploads.write')}", "HTTP_IDEMPOTENCY_KEY" => "avatar",
      "CONTENT_TYPE" => "multipart/form-data; boundary=Avatar",
      input: multipart_body("Avatar", PNG, tags: "avatar", rating: "safe"))
    post = Post.find(JSON.parse(upload.body).fetch("post_id"))
    path = "/me/preferences"
    body = { generation: 1, changes: { avatar_post_id: post.id } }
    post.update_columns(status: "active", rating: "e")
    assert_equal 404, personal_request(:post, path, body).status
    post.update_columns(rating: "s")
    assert_equal post.id, JSON.parse(personal_request(:post, path, body).body).fetch("avatar_post_id")
    post.update_columns(status: "deleted")
    assert_nil JSON.parse(personal_request(:get, path).body).fetch("avatar_post_id")
    assert_equal 200, personal_request(:post, path, { generation: 2, changes: { avatar_post_id: nil } }).status
    assert_nil Core::Preference.find(@user.id).avatar_post_id
  end
end
