# Rails runner, synthetic core_acceptance database only.
require_relative "media_v12"
require "active_support/testing/time_helpers"

class CoreMediaV12Acceptance
  include ActiveSupport::Testing::TimeHelpers

  def test_trash_round_trip_preserves_native_media_moderation_and_votes
    post = trash_upload
    assert_equal "pending", post.status
    parent = trash_upload("parent")
    post.update!(parent_id: parent.id)
    PostVote.create!(user_id: @user.id, post_id: post.id, score: 3)
    @user.update_columns(level: User.get_user_level(:admin), avatar_post_id: post.id)
    operation = Core::Ingestion.find_by!(post_id: post.id)
    before = operation.attributes
    uploads = @calls.dup
    @db.execute("INSERT INTO table_data (name, row_count) SELECT 'posts', count(*) FROM posts ON CONFLICT DO NOTHING")
    count = @db.select_value("SELECT row_count FROM table_data WHERE name = 'posts'")
    response = trash_delete(post)
    assert_equal 200, response.status, response.body
    item = JSON.parse(response.body)
    assert_equal %w[deleted_at expires_at generation post_id restorable], item.keys.sort
    assert_equal post.id, item.fetch("post_id")
    assert_equal 2, item.fetch("generation")
    assert_equal true, item.fetch("restorable")
    assert_nil item.fetch("expires_at")
    assert Time.iso8601(item.fetch("deleted_at")).utc?
    assert_equal "deleted", post.reload.status
    assert_nil @user.reload.avatar_post_id
    assert_equal count - 1, @db.select_value("SELECT row_count FROM table_data WHERE name = 'posts'")
    refute parent.reload.has_children?
    assert_equal({ "items" => [item], "next" => nil }, trash_list)
    assert_equal item, JSON.parse(trash_delete(post).body)
    assert_equal 409, trash_delete(post, reason: "changed").status
    assert_equal 409, trash_delete(post, key: "different").status
    assert_equal 1, Core::AuthzOutboxEvent.where(event_type: "source.invalidated", user_id: @user.id).count
    %w[original preview analysis-source].each do |suffix|
      assert_equal 404, trash_read("/posts/#{post.id}/#{suffix}").status
    end
    assert_equal 404, trash_read("/posts/#{post.id}").status
    assert_equal 409, trash_restore(post, 1).status
    assert_equal "deleted", post.reload.status

    restored = trash_restore(post, item.fetch("generation"))
    assert_equal 200, restored.status, restored.body
    assert_equal({ "post_id" => post.id, "restored" => true, "analysis_state" => "unknown" }, JSON.parse(restored.body))
    assert_equal "pending", post.reload.status
    assert parent.reload.has_children?
    assert_equal [[post.id, 3]], PostVote.where(post_id: [post.id, parent.id]).pluck(:post_id, :score)
    assert_equal count, @db.select_value("SELECT row_count FROM table_data WHERE name = 'posts'")
    assert_equal before, operation.reload.attributes
    assert_equal PNG, trash_read("/posts/#{post.id}/original").body.b
    assert_equal JPEG, trash_read("/posts/#{post.id}/preview").body.b
    assert_equal uploads, @calls
    assert_equal({ "items" => [], "next" => nil }, trash_list)
    assert_equal 409, trash_restore(post, 2).status
    assert_equal 409, trash_delete(post).status
    assert_equal "pending", post.reload.status
    again = JSON.parse(trash_delete(post, key: "new-cycle").body)
    assert_operator again.fetch("generation"), :>, 2
    assert_equal 409, trash_restore(post, 2).status
    assert_equal 200, trash_restore(post, again.fetch("generation")).status
  end

  def test_trash_rejects_unauthorized_legacy_held_untracked_and_invalid_requests
    post = trash_upload
    assert_equal 403, trash_read("/trash").status
    assert_equal 403, trash_delete(post).status
    assert_equal 403, trash_restore(post, 2).status
    @user.update_columns(level: User.get_user_level(:admin))
    assert_equal 401, trash_delete(post, scope: "core.library.read").status
    assert_equal 401, trash_read("/trash", scope: "core.library.write").status
    assert_equal 403, trash_delete(post, acr: "aal1").status unless ENV["CORE_EXECUTION_REQUIRE_AAL2"] == "0"
    assert_equal 422, trash_delete(post, reason: " ").status
    assert_equal 422, trash_delete(post, key: ["not-a-key"]).status
    assert_equal 422, trash_delete(post, key: "x" * 129).status
    assert_equal 422, trash_restore(post, "2").status
    assert_equal 422, trash_restore(post, 2**53).status
    assert_equal 422, trash_write("/posts/#{post.id}/soft-delete",
      { reason: "duplicate", idempotency_key: "key", user_id: @user.id }).status
    assert_equal 404, trash_delete(post, subject: "media-sub", path: "/posts/9007199254740992/soft-delete").status

    legacy = Post.find(Post.insert!({ user_id: @user.id, ip_addr: "127.0.0.1", rating: "s",
      md5: SecureRandom.hex(16), file_ext: "png" }, returning: [:id]).rows.first.first)
    assert_equal 404, trash_delete(legacy).status
    assert_equal "active", legacy.reload.status
    post.update_columns(is_held: true)
    assert_equal 404, trash_delete(post).status
    post.update_columns(is_held: false, status: "flagged")
    assert_equal 404, trash_delete(post).status
    post.update_columns(status: "deleted")
    assert_equal 404, trash_restore(post, 2).status
    assert_empty trash_list.fetch("items")
    assert_empty Core::TrashEntry.where(post_id: [post.id, legacy.id])
  end

  def test_trash_pages_only_visible_recoverable_entries_and_rechecks_authority
    @user.update_columns(level: User.get_user_level(:admin))
    other = Core::AccountOperator.new(operator_ref: "synthetic", evidence_ref: "trash:other")
      .provision!(name: "trash_admin", issuer: @issuer, subject: "trash-other").user
    other.update_columns(level: User.get_user_level(:admin))
    older, hidden, recent = %w[older hidden recent].map { |key| trash_upload(key) }
    [older, hidden, recent].each { |post| assert_equal 200, trash_delete(post, key: post.id.to_s).status }
    visibility = CONFIG.fetch("can_see_post")
    CONFIG["can_see_post"] = ->(_user, row) { row.id != hidden.id }
    assert_equal 404, trash_restore(hidden, 2).status
    assert_equal 404, trash_delete(hidden, key: hidden.id.to_s).status
    page = trash_list("?limit=1")
    assert_equal [recent.id], page.fetch("items").pluck("post_id")
    cursor = page.fetch("next")
    assert_match(/\A[A-Za-z0-9_-]{1,512}\z/, cursor)
    assert_equal 400, trash_read("/trash?cursor=#{cursor}", subject: "trash-other").status
    %w[limit=0 limit=101 limit=1x cursor= cursor=bogus user_id=1].each do |query|
      assert_equal 400, trash_read("/trash?#{query}").status
    end
    assert_equal 200, trash_restore(recent, 2, subject: "trash-other").status
    next_page = trash_list("?limit=1&cursor=#{cursor}")
    assert_equal [older.id], next_page.fetch("items").pluck("post_id")
    assert_nil next_page.fetch("next")
    other.update_columns(level: User.get_user_level(:member))
    assert_equal 403, trash_restore(older, 2, subject: "trash-other").status
    older.update_columns(user_id: other.id)
    assert_empty trash_list.fetch("items")
    assert_equal 409, trash_restore(older, 2).status
    assert_equal "deleted", older.reload.status
    older.update_columns(user_id: @user.id)
    entry = Core::TrashEntry.find_by!(post_id: older.id)
    entry.update!(expires_at: entry.deleted_at + 1.second)
    travel_to(entry.deleted_at + 2.seconds) do
      assert_empty trash_list.fetch("items")
      assert_equal 409, trash_restore(older, 2).status
    end
    assert_equal "deleted", older.reload.status
    Core::Account.find(@user.id).update!(state: "suspended")
    assert_equal 401, trash_restore(older, 2).status
  ensure
    CONFIG["can_see_post"] = visibility if visibility
  end

  def test_trash_blocks_local2_and_rolls_back_if_restored_visibility_fails
    post = trash_upload
    post.update_columns(status: "active")
    @user.update_columns(level: User.get_user_level(:admin))
    paths = [post.file_url, post.preview_url]
    fetch = ->(path) { @http.get("https://core.invalid#{path}", "REMOTE_ADDR" => "192.0.2.5") }
    paths.each { |path| assert_equal 200, fetch.call(path).status }
    assert_equal 200, trash_delete(post).status
    paths.each { |path| assert_equal 404, fetch.call(path).status }
    assert_raises(ActiveRecord::StatementInvalid) do
      Post.transaction(requires_new: true) { post.reload.undelete! }
    end
    visibility = CONFIG.fetch("can_see_post")
    CONFIG["can_see_post"] = ->(_user, row) { row.status == "deleted" }
    assert_equal 404, trash_restore(post, 2).status
    assert_equal "deleted", post.reload.status
    assert_nil Core::TrashEntry.find_by!(post_id: post.id).restored_at
    CONFIG["can_see_post"] = visibility
    assert_equal 200, trash_restore(post, 2).status
    paths.each { |path| assert_equal 200, fetch.call(path).status }
  ensure
    CONFIG["can_see_post"] = visibility if visibility
  end

  private

  def trash_upload(suffix = "")
    bytes = PNG + suffix.b
    boundary = "----TrashIngestionBoundary"
    response = @http.post("https://core.invalid/core/v1/ingestions",
      "HTTP_AUTHORIZATION" => "Bearer #{api_token('core.uploads.write')}",
      "HTTP_IDEMPOTENCY_KEY" => "trash-upload-#{suffix}",
      "CONTENT_TYPE" => "multipart/form-data; boundary=#{boundary}",
      input: multipart_body(boundary, bytes, tags: "trash_fixture", rating: "safe"))
    assert_equal 201, response.status, response.body
    Post.find(JSON.parse(response.body).fetch("post_id"))
  end

  def trash_read(path, scope: "core.library.read", subject: "media-sub")
    @http.get("https://core.invalid/core/v1#{path}",
      "HTTP_AUTHORIZATION" => "Bearer #{api_token(scope, subject: subject)}")
  end

  def trash_list(query = "")
    response = trash_read("/trash#{query}")
    assert_equal 200, response.status, response.body
    JSON.parse(response.body)
  end

  def trash_write(path, body, scope: "core.library.write", **claims)
    @http.post("https://core.invalid/core/v1#{path}",
      "HTTP_AUTHORIZATION" => "Bearer #{api_token(scope, **claims)}",
      "CONTENT_TYPE" => "application/json", input: JSON.generate(body))
  end

  def trash_delete(post, key: "test-delete", reason: "duplicate", path: "/posts/#{post.id}/soft-delete", **claims)
    trash_write(path, { reason: reason, idempotency_key: key }, **claims)
  end

  def trash_restore(post, generation, **claims)
    trash_write("/trash/#{post.id}/restore", { generation: generation }, **claims)
  end
end
