# Run separately from the rollback-only fixtures: the two HTTP requests
# must use different PostgreSQL transactions and see the same committed rows.
require_relative "trash"

class CoreMediaV12Acceptance
  def test_library_concurrent_writes
    post = trash_upload("race")
    @user.update_columns(level: User.get_user_level(:admin))
    ids = [post.id, library_post("pool_second").id, library_post("pool_third").id]
    @db.commit_transaction

    statuses = race_requests do |n|
      personal_request(:post, "/me/preferences", { generation: 1, changes: { display_name: "Editor #{n}" } })
    end
    assert_equal [200, 409], statuses
    assert_equal 2, Core::Preference.find(@user.id).generation

    pool = personal_request(:post, "/pools", { name: "Order", post_ids: ids, idempotency_key: "order" })
    assert_equal 201, pool.status, pool.body
    path = "/pools/#{JSON.parse(pool.body).fetch('id')}"
    orders = [ids.rotate, ids.reverse]
    statuses = race_requests do |n|
      personal_request(:patch, path, { name: "Order #{n}", post_ids: orders[n], generation: 1 })
    end
    assert_equal [200, 409], statuses
    saved = library_read(path)
    assert_equal 2, saved.fetch("generation")
    assert_includes orders.each_with_index.map { |order, i| ["Order #{i}", order] }, saved.values_at("name", "post_ids")

    assert_equal [200, 409], race_requests { |n| trash_delete(post, key: "request-#{n}") }
    assert_equal 1, Core::TrashEntry.where(post_id: post.id).count
    assert_equal saved.fetch("post_ids") - [post.id], library_read(path).fetch("post_ids")
    assert_equal [200, 409], race_requests { trash_restore(post, 2) }
    assert_equal saved, library_read(path)
    assert_equal "pending", post.reload.status
  end

  private

  def race_requests
    ready = Queue.new
    start = Queue.new
    writers = 2.times.map do |n|
      Thread.new do
        ActiveRecord::Base.connection_pool.with_connection do
          ready << true
          start.pop
          yield(n).status
        end
      end
    end
    2.times { assert ready.pop(timeout: 5), "writer did not acquire a connection" }
    start.close
    writers.map(&:value).sort
  ensure
    start.close
    writers&.each(&:join)
  end
end
