class CoreMediaV12Acceptance < Minitest::Test
  def test_private_pool_order_conflict_and_redaction
    ids = 8.times.map { |i| library_post("series_#{i}").id }
    request = { name: "Series", post_ids: ids, cover_post_id: ids.last, idempotency_key: "series-1" }
    response = personal_request(:post, "/pools", request)
    assert_equal 201, response.status, response.body
    id = JSON.parse(response.body).fetch("id")
    path = "/pools/#{id}"
    assert_equal id, JSON.parse(personal_request(:post, "/pools", request).body).fetch("id")
    assert_equal 409, personal_request(:post, "/pools", request.merge(name: "Another")).status
    Core::AccountOperator.new(operator_ref: "synthetic", evidence_ref: "media:pool")
      .provision!(name: "pool_user", issuer: @issuer, subject: "pool-sub")
    assert_equal 404, personal_request(:get, path, subject: "pool-sub").status
    order = ids.first(7).insert(1, ids.last)
    edit = request.except(:idempotency_key).merge(generation: 1, post_ids: order)
    assert_equal 200, personal_request(:patch, path, edit).status
    assert_equal 409, personal_request(:patch, path, edit).status
    assert_equal order, JSON.parse(personal_request(:get, path).body).fetch("post_ids")
    Post.find(ids.last).update_columns(status: "deleted")
    view = JSON.parse(personal_request(:get, path).body)
    assert_nil view.fetch("cover_post_id")
    assert_equal ids.first(7), view.fetch("post_ids")
    assert_equal 404, personal_request(:patch, path, edit.merge(generation: 2, post_ids: ids.first(7), cover_post_id: nil)).status
    assert_equal order, Core::Collection.find(id).post_ids
  end

  def test_smart_collection_live_rules_and_signed_pagination
    path = "/smart-collections"
    body = { name: "Night", filters: { tags: "night", match: "exact", sort: "newest" }, idempotency_key: "night" }
    assert_equal 422, personal_request(:post, path, body.merge(filters: { model: "vision" })).status
    created = personal_request(:post, path, body)
    assert_equal 201, created.status, created.body
    id = JSON.parse(created.body).fetch("id")
    first = library_post("night")
    filters = JSON.parse(personal_request(:get, "#{path}/#{id}").body).fetch("filters")
    query = "/posts?#{filters.to_query}"
    assert_equal [first.id], library_read(query).fetch("items").pluck("id")
    second = library_post("night sky")
    assert_equal [second.id, first.id], library_read(query).fetch("items").pluck("id")
    assert_equal 201, personal_request(:post, path, body.merge(idempotency_key: "new", name: "New")).status
    cursor = library_read("#{path}?limit=1").fetch("next")
    assert_match(/\A[A-Za-z0-9_-]{1,512}\z/, cursor)
    assert_equal "New", library_read("#{path}?cursor=#{cursor}").fetch("items").first.fetch("name")
    assert_equal 422, personal_request(:get, "#{path}?q=New&cursor=#{cursor}").status
    assert_equal 422, personal_request(:get, "/pools?cursor=#{cursor}").status
    update = body.except(:idempotency_key).merge(generation: 1, filters: { rating: "s" })
    assert_equal 200, personal_request(:patch, "#{path}/#{id}", update).status
    assert_equal 409, personal_request(:patch, "#{path}/#{id}", update).status
    reordered = { name: "Night", filters: { sort: "newest", match: "exact", tags: "night" }, idempotency_key: "night" }
    assert_equal id, JSON.parse(personal_request(:post, path, reordered).body).fetch("id")
    colon_post = library_post("re:zero")
    colon_query = "/posts?tags=re%3Azero&match=exact&sort=newest"
    assert_equal [colon_post.id], library_read(colon_query).fetch("items").pluck("id")
    assert_equal 201, personal_request(:post, path, { name: "Colon", filters: { tags: "re:zero", match: "exact" }, idempotency_key: "colon-tag" }).status
    assert_equal 404, personal_request(:post, "/posts/3000000000/favorite", { favorite: true }).status
    assert_equal 404, personal_request(:get, "/posts/3000000000").status
  end
end
