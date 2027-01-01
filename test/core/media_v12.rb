# Rails runner, synthetic core_acceptance database only.
require "minitest/autorun"
require "rack/mock"
require "stringio"
require_relative "preferences"
require_relative "collections"

class CoreMediaV12Acceptance < Minitest::Test
  PNG = Base64.strict_decode64("iVBORw0KGgoAAAANSUhEUgAAABQAAAAeCAIAAACjcKk8AAAAIklEQVR4nGP8//8/A7mAiWydo5pHNY9qHtU8qnlU8xDQDAA1eAM5pHzkHQAAAABJRU5ErkJggg==").freeze
  JPEG = Base64.strict_decode64("/9j/4AAQSkZJRgABAQAAAQABAAD/2wBDAAgGBgcGBQgHBwcJCQgKDBQNDAsLDBkSEw8UHRofHh0aHBwgJC4nICIsIxwcKDcpLDAxNDQ0Hyc5PTgyPC4zNDL/2wBDAQkJCQwLDBgNDRgyIRwhMjIyMjIyMjIyMjIyMjIyMjIyMjIyMjIyMjIyMjIyMjIyMjIyMjIyMjIyMjIyMjIyMjL/wAARCAAeABQDASIAAhEBAxEB/8QAFQABAQAAAAAAAAAAAAAAAAAAAAf/xAAUEAEAAAAAAAAAAAAAAAAAAAAA/8QAFAEBAAAAAAAAAAAAAAAAAAAAAP/EABQRAQAAAAAAAAAAAAAAAAAAAAD/2gAMAwEAAhEDEQA/AL+AAAAAAAD/2Q==").freeze

  def setup
    raise "Disposable database required" unless ActiveRecord::Base.connection_db_config.database == "core_acceptance"

    @db = ActiveRecord::Base.connection
    @db.begin_transaction(joinable: false)
    settings = {
      "CORE_ACCOUNT_OPERATOR" => "enabled", "CORE_ACCOUNT_OPERATOR_ROLE" => @db.select_value("SELECT current_user"),
      "CORE_OIDC_ISSUER" => "https://media-issuer.invalid", "CORE_OIDC_CLIENT_ID" => "core-browser",
      "CORE_OIDC_AUTHORIZATION_URL" => "https://media-issuer.invalid/authorize",
      "CORE_OIDC_TOKEN_URL" => "https://media-issuer.invalid/token", "CORE_OIDC_JWKS_URL" => "https://media-issuer.invalid/jwks",
      "CORE_OIDC_REDIRECT_URI" => "https://core.invalid/core/auth/callback",
      "CORE_OIDC_API_AUDIENCE" => "core-api", "CORE_OIDC_API_CLIENTS" => "frontend-gateway",
      "CORE_DIRECT_INGESTION" => "1", "CORE_MAX_UPLOAD_BYTES" => "1048576",
      "CORE_OIDC_EXECUTION_AUDIENCE" => "core-execution", "CORE_OIDC_EXECUTION_CLIENTS" => "backend-fixture"
    }
    @env_keys = settings.keys
    @previous = ENV.to_h.slice(*@env_keys)
    ENV.update(settings)
    @issuer = settings.fetch("CORE_OIDC_ISSUER")
    operator = Core::AccountOperator.new(operator_ref: "synthetic", evidence_ref: "media:fixture")
    @user = operator.provision!(name: "media_owner", issuer: @issuer, subject: "media-sub").user
    @key = OpenSSL::PKey::RSA.generate(2048)
    @http = Rack::MockRequest.new(Rails.application)
    @request = Core::HttpsJson.method(:request)
    jwk = JWT::JWK.new(@key.public_key, kid: "media-kid")
    Core::Oidc::JWKS_CACHE.clear
    Core::HttpsJson.define_singleton_method(:request) { |_, _| { "keys" => [jwk.export.transform_keys(&:to_s)] } }
    @configured = Core::IngestionWorkers.method(:configured?)
    @exchange = Core::IngestionWorkers.instance_method(:exchange)
    Core::IngestionWorkers.define_singleton_method(:configured?) { true }
    fixture = method(:worker_reply)
    Core::IngestionWorkers.define_method(:exchange) { |role, req| fixture.call(role, req) }
    @calls = []
  end

  def teardown
    Core::HttpsJson.define_singleton_method(:request, @request) if @request
    Core::Oidc::JWKS_CACHE.clear
    if @configured
      Core::IngestionWorkers.define_singleton_method(:configured?, @configured)
      Core::IngestionWorkers.define_method(:exchange, @exchange)
      Core::IngestionWorkers.send(:private, :exchange)
    end
    @db.rollback_transaction if @db&.transaction_open?
    @env_keys&.each { |name| ENV.delete(name) }
    ENV.update(@previous || {})
  end

  def test_readiness_reflects_real_ingestion_state
    res = @http.get("https://core.invalid/core/v1/readiness")
    assert_equal 200, res.status
    assert_equal true, JSON.parse(res.body).fetch("ingestion")
    assert_equal true, JSON.parse(res.body).fetch("ingestion_enabled")

    ENV["CORE_DIRECT_INGESTION"] = "0"
    res2 = @http.get("https://core.invalid/core/v1/readiness")
    assert_equal 200, res2.status
    assert_equal false, JSON.parse(res2.body).fetch("ingestion")
    assert_equal false, JSON.parse(res2.body).fetch("ingestion_enabled")

    ENV["CORE_DIRECT_INGESTION"] = "1"
    Core::IngestionWorkers.define_singleton_method(:configured?) { false }
    unavailable = JSON.parse(@http.get("https://core.invalid/core/v1/readiness").body)
    assert_equal true, unavailable.fetch("ingestion_enabled")
    assert_equal false, unavailable.fetch("ingestion")

    [nil, "invalid"].each do |setting|
      ENV["CORE_DIRECT_INGESTION"] = setting
      unknown = JSON.parse(@http.get("https://core.invalid/core/v1/readiness").body)
      refute unknown.key?("ingestion_enabled")
      assert_equal false, unknown.fetch("ingestion")
    end
  end

  def test_visible_window_counts_only_authorized_rows
    # Exercise the production keyset loop with a hidden prefix spanning a batch.
    scope = Post.from("(SELECT generate_series(1, 40) AS id) AS posts")
    controller = Core::MediaController.new
    newest = controller.send(:visible_post_window, scope, 2, false) { |row| row.id <= 5 }
    assert_equal [5, 4, 3], newest.map(&:id)
    oldest = controller.send(:visible_post_window, scope, 2, true) { |row| row.id >= 39 }
    assert_equal [39, 40], oldest.map(&:id)
  end

  def test_favorite_sets_caller_state_without_mutating_legacy_votes
    post = library_post("gallery_favorite")
    legacy = library_post("gallery_legacy_favorite")
    other = Core::AccountOperator.new(operator_ref: "synthetic", evidence_ref: "media:other")
      .provision!(name: "media_other", issuer: @issuer, subject: "media-other-sub").user
    PostVote.create!(user_id: other.id, post_id: post.id, score: 2)
    PostVote.create!(user_id: @user.id, post_id: post.id, score: 1)
    PostVote.create!(user_id: @user.id, post_id: legacy.id, score: 3)
    post.recalculate_score
    legacy.recalculate_score
    votes_before = PostVote.where(post_id: [post.id, legacy.id]).order(:id).pluck(:id, :score, :updated_at)
    scores_before = Post.where(id: [post.id, legacy.id]).order(:id).pluck(:score)

    assert_equal true, library_read("/posts/#{legacy.id}").fetch("is_favorite")
    2.times do
      response = set_favorite(post, { favorite: true })
      assert_equal 200, response.status, response.body
      assert_equal({ "post_id" => post.id, "is_favorite" => true }, JSON.parse(response.body))
    end
    assert_equal true, library_read("/posts/#{post.id}").fetch("is_favorite")
    assert_equal false, library_read("/posts/#{post.id}", subject: "media-other-sub").fetch("is_favorite")
    favorites = library_read("/posts?collection=favorites")
    assert_equal [legacy.id, post.id], favorites.fetch("items").pluck("id")
    assert_equal [true, true], favorites.fetch("items").pluck("is_favorite")

    read_only = set_favorite(post, { favorite: false }, scope: "core.library.read")
    assert_equal 401, read_only.status, read_only.body
    assert_equal 422, set_favorite(post, { favorite: "false" }).status
    assert_equal true, library_read("/posts/#{post.id}").fetch("is_favorite")
    assert_equal 200, set_favorite(post, { favorite: false }).status
    2.times { assert_equal 200, set_favorite(legacy, { favorite: false }).status }
    assert_equal false, library_read("/posts/#{legacy.id}").fetch("is_favorite")
    assert_empty library_read("/posts?collection=favorites").fetch("items")
    assert_equal votes_before, PostVote.where(post_id: [post.id, legacy.id]).order(:id).pluck(:id, :score, :updated_at)
    assert_equal scores_before, Post.where(id: [post.id, legacy.id]).order(:id).pluck(:score)

    held = library_post("gallery_held", user: other, is_held: true)
    assert_equal 404, set_favorite(held, { favorite: true }).status
    Post.where(id: post.id).update_all(status: "deleted")
    assert_equal 404, set_favorite(post, { favorite: true }).status
  end

  def test_post_filters_apply_before_keyset_paging_and_preserve_contains_default
    cat = library_post("filtercat", width: 400, height: 600)
    library_post("filtercat_ears", width: 400, height: 600)
    library_post("filtercat filterdog", width: 400, height: 600)
    library_post("filtercat", width: 399, height: 600)
    library_post("filtercat", width: 400, height: 599)
    library_post("filtercat", width: 400, height: 600, rating: "q")
    last_cat = library_post("filtercat", width: 800, height: 900)
    PostVote.create!(user_id: @user.id, post_id: cat.id, score: 3)
    PostVote.create!(user_id: @user.id, post_id: last_cat.id, score: 3)

    query = "tags=filtercat&match=exact&exclude=filterdog&min_width=400&min_height=600&rating=s&sort=oldest&limit=1"
    page = library_read("/posts?#{query}")
    assert_equal true, page.fetch("filters_applied")
    assert_equal [cat.id], page.fetch("items").pluck("id")
    assert_equal cat.id.to_s, page.fetch("next")
    page = library_read("/posts?#{query}&after=#{page.fetch('next')}")
    assert_equal [last_cat.id], page.fetch("items").pluck("id")
    assert_nil page.fetch("next")
    assert_equal [cat.id], library_read("/posts?#{query}&collection=favorites").fetch("items").pluck("id")

    legacy = library_read("/posts?tags=filtercat")
    refute legacy.key?("filters_applied")
    assert_includes legacy.fetch("items").flat_map { |item| item.fetch("tags") }, "filtercat_ears"
    contains = library_read("/posts?tags=filtercat&match=contains&exclude=dog")
    assert_includes contains.fetch("items").flat_map { |item| item.fetch("tags") }, "filtercat_ears"
    refute_includes contains.fetch("items").flat_map { |item| item.fetch("tags") }, "filterdog"
    ["match=prefix", "match=exact&tags=order%3Aid", "exclude=-dog", "min_width=0", "min_height%5Bx%5D=40"].each do |invalid|
      response = @http.get("https://core.invalid/core/v1/posts?#{invalid}",
        "HTTP_AUTHORIZATION" => "Bearer #{api_token('core.library.read')}")
      assert_equal 400, response.status, response.body
      assert_equal "invalid_post_filter", JSON.parse(response.body).dig("error", "code")
    end
  end

  def test_saved_post_filters_are_validated_without_request_parameters
    assert_equal({ "tags" => "あおい_空 山", "match" => "exact", "min_width" => 400 },
      Core::PostFilters.validate!({ tags: "  あおい_空  山 ", match: "exact", min_width: 400 }))

    [
      { tags: "night\nblue" }, { tags: "night*" }, { tags: "a b c d e f", exclude: "g" },
      { tags: "x" * 81 }, { tags: (["x" * 80] * 4).join(" ") }, { tags: "landscape -duplicate" },
      { rating: "all" }, { match: nil }, { min_height: 100_001 }, { min_height: 2.5 },
      { tags: ["cat"] }, { limit: 20 }, { after: "12" }, { provider: "fixture" },
      { tags: "cat", "tags" => "dog" }, []
    ].each do |invalid|
      assert_raises(Core::PostFilters::Invalid) { Core::PostFilters.validate!(invalid) }
    end
  end

  def test_tag_lookup_deduplicates_approved_aliases_and_uses_visible_counts_and_categories
    post = library_post("copyright:gallery_night character:gallery_cast artist:gallery_artist")
    tag = Tag.find_by!(name: "gallery_night")
    TagAlias.create!(name: "夜景", alias_id: tag.id)
    TagAlias.create!(name: "夜空", alias_id: tag.id)
    TagAlias.create!(name: "gallery_night_sky", alias_id: tag.id)
    TagAlias.create!(name: "夜色", alias_id: tag.id, is_pending: true)
    hidden = library_post("gallery_night gallery_hidden_tag")
    tag_for_hidden = Tag.find_by!(name: "gallery_hidden_tag")
    TagAlias.create!(name: "夜隠", alias_id: tag_for_hidden.id)
    visibility = CONFIG.fetch("can_see_post")
    CONFIG["can_see_post"] = ->(_user, row) { row.id != hidden.id }

    matches = library_read("/tags?#{URI.encode_www_form(q: '夜', limit: 20)}")
    assert_nil matches.fetch("next")
    assert_equal [{
      "id" => tag.id, "name" => "gallery_night", "tag_type" => CONFIG["tag_types"]["Copyright"],
      "post_count" => 1, "aliases" => ["gallery_night_sky", "夜景", "夜空"]
    }], matches.fetch("items")
    assert_equal [tag.id], library_read("/tags?q=gallery_night").fetch("items").pluck("id")
    assert_equal 1, library_read("/tags?q=gallery_night&limit=1").fetch("items").size
    assert_empty library_read("/tags?#{URI.encode_www_form(q: '夜色')}").fetch("items")
    expected = { "gallery_night" => "copyright", "gallery_cast" => "character", "gallery_artist" => "artist" }
    assert_equal expected, library_read("/posts/#{post.id}").fetch("tag_types")
    assert_equal expected, library_read("/posts?tags=gallery_cast").dig("items", 0, "tag_types")
  ensure
    CONFIG["can_see_post"] = visibility if visibility
  end

  def test_bearer_ingestion_original_readback_and_additive_writeback
    upload_token = api_token("core.uploads.write")
    read_token = api_token("core.library.read")
    write_token = api_token("core.library.write")

    # 1) Create ingestion via Bearer
    boundary = "----BooeluoTestBoundary"
    body = multipart_body(boundary, PNG, tags: "human_tag", rating: "safe")
    res = @http.post("https://core.invalid/core/v1/ingestions",
      "HTTP_AUTHORIZATION" => "Bearer #{upload_token}",
      "HTTP_IDEMPOTENCY_KEY" => "ing-001",
      "CONTENT_TYPE" => "multipart/form-data; boundary=#{boundary}",
      input: body)
    assert_equal 201, res.status, res.body
    created = JSON.parse(res.body)
    post_id = created.fetch("post_id")
    assert_equal Digest::SHA256.hexdigest(PNG), created.fetch("sha256")
    assert_equal %w[scan decode scan], @calls

    # 2) Idempotent replay returns 200 with same post_id
    replay = @http.post("https://core.invalid/core/v1/ingestions",
      "HTTP_AUTHORIZATION" => "Bearer #{upload_token}",
      "HTTP_IDEMPOTENCY_KEY" => "ing-001",
      "CONTENT_TYPE" => "multipart/form-data; boundary=#{boundary}",
      input: body)
    assert_equal 200, replay.status
    assert_equal post_id, JSON.parse(replay.body).fetch("post_id")

    # Lookup is scoped to the caller and the exact original idempotency key.
    assert_equal "ing-001", created.fetch("idempotency_key")
    lookup = @http.get("https://core.invalid/core/v1/ingestions?idempotency_key=ing-001",
      "HTTP_AUTHORIZATION" => "Bearer #{read_token}")
    assert_equal 200, lookup.status
    items = JSON.parse(lookup.body).fetch("items")
    assert_equal 1, items.size
    assert_equal "ing-001", items.first.fetch("idempotency_key")
    assert_equal post_id, items.first.fetch("post_id")
    assert_equal "published", items.first.fetch("status")
    missing = @http.get("https://core.invalid/core/v1/ingestions?idempotency_key=missing-key",
      "HTTP_AUTHORIZATION" => "Bearer #{read_token}")
    assert_empty JSON.parse(missing.body).fetch("items")
    malformed = @http.get("https://core.invalid/core/v1/ingestions?idempotency_key%5B%5D=ing-001",
      "HTTP_AUTHORIZATION" => "Bearer #{read_token}")
    assert_equal 400, malformed.status
    operator = Core::AccountOperator.new(operator_ref: "synthetic", evidence_ref: "media:other")
    operator.provision!(name: "media_other", issuer: @issuer, subject: "media-other-sub")
    other = @http.get("https://core.invalid/core/v1/ingestions?idempotency_key=ing-001",
      "HTTP_AUTHORIZATION" => "Bearer #{api_token("core.library.read", subject: "media-other-sub")}")
    assert_equal 200, other.status
    assert_empty JSON.parse(other.body).fetch("items")
    cursor = created.fetch("ingestion_id")
    foreign = @http.get("https://core.invalid/core/v1/ingestions?before=#{cursor}",
      "HTTP_AUTHORIZATION" => "Bearer #{api_token("core.library.read", subject: "media-other-sub")}")
    assert_equal 404, foreign.status
    mixed = @http.get("https://core.invalid/core/v1/ingestions?idempotency_key=ing-001&before=#{cursor}",
      "HTTP_AUTHORIZATION" => "Bearer #{read_token}")
    assert_equal 400, mixed.status
    history = @http.get("https://core.invalid/core/v1/ingestions",
      "HTTP_AUTHORIZATION" => "Bearer #{read_token}")
    refute_includes history.body, "request_key"
    refute_includes history.body, "ing-001"

    # 3) Oversized upload (> CORE_MAX_UPLOAD_BYTES) returns 413
    big_body = multipart_body(boundary, PNG + ("\x00" * 1_048_576), tags: "big", rating: "safe")
    too_big = @http.post("https://core.invalid/core/v1/ingestions",
      "HTTP_AUTHORIZATION" => "Bearer #{upload_token}",
      "HTTP_IDEMPOTENCY_KEY" => "ing-big",
      "CONTENT_TYPE" => "multipart/form-data; boundary=#{boundary}",
      input: big_body)
    assert_equal 413, too_big.status

    # 4) Original media readback (SHA-256 + nosniff)
    orig = @http.get("https://core.invalid/core/v1/posts/#{post_id}/original",
      "HTTP_AUTHORIZATION" => "Bearer #{read_token}")
    assert_equal 200, orig.status
    assert_equal PNG, orig.body.b
    assert_equal "nosniff", orig["X-Content-Type-Options"]
    assert_equal Digest::SHA256.hexdigest(PNG), orig["X-Booeluo-SHA256"]

    # The immutable native source descriptor is owner-only, does not carry
    # image bytes, and is not a publication or provider-transfer operation.
    source_url = "https://core.invalid/core/v1/posts/#{post_id}/analysis-source"
    manifest = @http.get(source_url, "HTTP_AUTHORIZATION" => "Bearer #{read_token}")
    assert_equal 200, manifest.status, manifest.body
    source = JSON.parse(manifest.body)
    assert_equal %w[content_type file_size ingestion_id md5 media_revision post_id schema_version sha256 verified_at], source.keys.sort
    assert_equal 1, source.fetch("schema_version")
    assert_equal 1, source.fetch("media_revision")
    assert_equal post_id, source.fetch("post_id")
    assert_equal created.fetch("ingestion_id"), source.fetch("ingestion_id")
    assert_equal Digest::SHA256.hexdigest(PNG), source.fetch("sha256")
    assert_equal Digest::MD5.hexdigest(PNG), source.fetch("md5")
    assert_equal PNG.bytesize, source.fetch("file_size")
    assert_equal "image/png", source.fetch("content_type")
    assert_equal Core::Ingestion.find(source.fetch("ingestion_id")).verified_at.utc.iso8601(6), source.fetch("verified_at")
    assert_includes manifest["Cache-Control"], "no-store"
    assert_equal 401, @http.get(source_url).status
    assert_equal 401, @http.get(source_url, "HTTP_AUTHORIZATION" => "Bearer #{upload_token}").status
    assert_equal 404, @http.get(source_url,
      "HTTP_AUTHORIZATION" => "Bearer #{api_token("core.library.read", subject: "media-other-sub")}").status
    assert_equal %w[scan decode scan], @calls

    batch_source_url = "https://core.invalid/core/v1/analysis-sources"
    batch_sources = lambda do |ids, token = read_token|
      @http.post(batch_source_url, "HTTP_AUTHORIZATION" => "Bearer #{token}",
        "CONTENT_TYPE" => "application/json", input: JSON.generate(post_ids: ids))
    end
    batch = batch_sources.call([post_id, 2**63 - 1])
    assert_equal 200, batch.status, batch.body
    assert_equal({ "schema_version" => 1, "items" => [source] }, JSON.parse(batch.body))
    assert_equal [], JSON.parse(batch_sources.call([post_id], api_token("core.library.read", subject: "media-other-sub")).body).fetch("items")
    assert_equal 401, batch_sources.call([post_id], upload_token).status
    assert_equal 422, batch_sources.call([post_id, post_id]).status
    assert_equal 422, batch_sources.call((1..65).to_a).status
    assert_equal 422, batch_sources.call([0]).status
    assert_equal 422, batch_sources.call([post_id.to_s]).status
    assert_equal %w[scan decode scan], @calls

    # Wrong scope rejected
    assert_equal 401, @http.get("https://core.invalid/core/v1/posts/#{post_id}/original",
      "HTTP_AUTHORIZATION" => "Bearer #{upload_token}").status

    # 5) Additive tag writeback preserves human_tag and enforces digest CAS
    initial_digest = "sha256:#{Digest::SHA256.hexdigest("human_tag")}"
    wb_bad = @http.post("https://core.invalid/core/v1/posts/#{post_id}/tags/additive",
      "HTTP_AUTHORIZATION" => "Bearer #{write_token}",
      "CONTENT_TYPE" => "application/json",
      input: JSON.generate({
        idempotency_key: "wb-bad",
        expected_tag_digest: "sha256:#{"0" * 64}",
        add_tags: ["ai_tag"]
      }))
    assert_equal 409, wb_bad.status

    wb_ok = @http.post("https://core.invalid/core/v1/posts/#{post_id}/tags/additive",
      "HTTP_AUTHORIZATION" => "Bearer #{write_token}",
      "CONTENT_TYPE" => "application/json",
      input: JSON.generate({
        idempotency_key: "wb-001",
        expected_tag_digest: initial_digest,
        add_tags: ["ai_tag", "human_tag"]
      }))
    assert_equal 200, wb_ok.status, wb_ok.body
    wb_json = JSON.parse(wb_ok.body)
    assert_equal %w[ai_tag human_tag], wb_json.fetch("tags")
    assert_equal ["ai_tag"], wb_json.fetch("added")
    assert_equal ["human_tag"], wb_json.fetch("skipped")

    # Idempotent replay returns 200
    wb_replay = @http.post("https://core.invalid/core/v1/posts/#{post_id}/tags/additive",
      "HTTP_AUTHORIZATION" => "Bearer #{write_token}",
      "CONTENT_TYPE" => "application/json",
      input: JSON.generate({
        idempotency_key: "wb-001",
        expected_tag_digest: initial_digest,
        add_tags: ["ai_tag", "human_tag"]
      }))
    assert_equal 200, wb_replay.status
    assert_equal wb_json.fetch("tag_digest"), JSON.parse(wb_replay.body).fetch("tag_digest")

    # Deleted post returns 404 on /original and /analysis-source
    Post.where(id: post_id).update_all(status: "deleted")
    assert_equal 404, @http.get(source_url, "HTTP_AUTHORIZATION" => "Bearer #{read_token}").status
    assert_equal [], JSON.parse(batch_sources.call([post_id]).body).fetch("items")
    assert_equal 404, @http.get("https://core.invalid/core/v1/posts/#{post_id}/original",
      "HTTP_AUTHORIZATION" => "Bearer #{read_token}").status
  end

  def test_large_upload_between_1mib_and_16mib_persists_and_over_16mib_returns_413
    ENV["CORE_MAX_UPLOAD_BYTES"] = "16777216"
    upload_token = api_token("core.uploads.write")
    read_token = api_token("core.library.read")
    boundary = "----BooeluoLargeBoundary"

    # 1.5 MiB benign PNG payload persists cleanly in PostgreSQL core_ingestions
    large_png = (PNG + ("\x00".b * 1_572_864)).b
    body = multipart_body(boundary, large_png, tags: "large_ok", rating: "safe")
    res = @http.post("https://core.invalid/core/v1/ingestions",
      "HTTP_AUTHORIZATION" => "Bearer #{upload_token}",
      "HTTP_IDEMPOTENCY_KEY" => "ing-large-1500k",
      "CONTENT_TYPE" => "multipart/form-data; boundary=#{boundary}",
      input: body)
    assert_equal 201, res.status, res.body
    created = JSON.parse(res.body)
    assert_equal large_png.bytesize, created.fetch("file_size")
    assert_equal Digest::SHA256.hexdigest(large_png), created.fetch("sha256")

    orig = @http.get("https://core.invalid/core/v1/posts/#{created.fetch("post_id")}/original",
      "HTTP_AUTHORIZATION" => "Bearer #{read_token}")
    assert_equal 200, orig.status
    assert_equal large_png.bytesize, orig.body.bytesize
    assert_equal Digest::SHA256.hexdigest(large_png), orig["X-Booeluo-SHA256"]

    # > 16 MiB still fails closed with HTTP 413
    oversized = (PNG + ("\x00".b * 16_777_216)).b
    too_big = @http.post("https://core.invalid/core/v1/ingestions",
      "HTTP_AUTHORIZATION" => "Bearer #{upload_token}",
      "HTTP_IDEMPOTENCY_KEY" => "ing-over-16m",
      "CONTENT_TYPE" => "multipart/form-data; boundary=#{boundary}",
      input: multipart_body(boundary, oversized, tags: "too_big", rating: "safe"))
    assert_equal 413, too_big.status
  end

  def test_native_execution_media_is_bound_to_job_and_revocable
    boundary = "----NativeMediaJobBoundary"
    created = @http.post("https://core.invalid/core/v1/ingestions",
      "HTTP_AUTHORIZATION" => "Bearer #{api_token('core.uploads.write')}",
      "HTTP_IDEMPOTENCY_KEY" => "native-job-ing",
      "CONTENT_TYPE" => "multipart/form-data; boundary=#{boundary}",
      input: multipart_body(boundary, PNG, tags: "fixture", rating: "safe"))
    assert_equal 201, created.status, created.body
    post_id = JSON.parse(created.body).fetch("post_id")
    source = JSON.parse(@http.get("https://core.invalid/core/v1/posts/#{post_id}/analysis-source",
      "HTTP_AUTHORIZATION" => "Bearer #{api_token('core.library.read')}").body)
    registry = Core::Registry.new(@user)
    _, conn = registry.create!(name: "Native Connection", kind: "connection", settings: {
      "protocol" => "https-json", "endpoint" => "https://example.invalid/v1", "credential_ref" => "security:fixture",
      "provider" => "openrouter", "dialect" => "openai_v1", "auth" => "bearer", "capabilities" => ["vision"] })
    _, model = registry.create!(name: "Native Model", kind: "model", dependency_id: conn.id,
      settings: { "model_code" => "fixture", "capabilities" => ["vision"], "modalities" => ["text", "image"] })
    profile, rev = registry.create!(name: "Native Profile", kind: "profile", settings: {},
      bindings: [{ "model_revision_id" => model.id, "role" => "vision", "priority" => 0 }])
    registry.activate!(profile.id, generation: 0, revision_id: rev.id)
    job_id = SecureRandom.uuid
    workload = "spiffe://security.example.internal/workload/backend"
    cert = OpenSSL::X509::Certificate.new
    cert.version = 2
    cert.serial = 1
    cert.subject = OpenSSL::X509::Name.parse("/CN=backend")
    cert.issuer = cert.subject
    cert.public_key = @key.public_key
    cert.not_before = Time.now - 60
    cert.not_after = Time.now + 3600
    ef = OpenSSL::X509::ExtensionFactory.new
    ef.subject_certificate = cert
    ef.issuer_certificate = cert
    cert.add_extension(ef.create_extension("subjectAltName", "URI:#{workload}"))
    cert.sign(@key, OpenSSL::Digest::SHA256.new)
    now = Time.now.to_i
    token = JWT.encode({ "iss" => @issuer, "sub" => "media-sub", "aud" => "core-execution", "iat" => now,
      "exp" => now + 45, "jti" => SecureRandom.uuid, "client_id" => "backend-fixture",
      "scope" => "core.registry.execute", "core_resource_id" => profile.id, "core_revision_id" => rev.id,
      "core_job_id" => job_id, "acr" => "aal2", "act" => { "sub" => workload } },
      @key, "RS256", kid: "media-kid", typ: "at+jwt")
    snap = @http.post("https://core.invalid/core/v1/execution-snapshot",
      "HTTP_AUTHORIZATION" => "Bearer #{token}", "puma.peercert" => cert)
    assert_equal 200, snap.status, snap.body
    snapshot = JSON.parse(snap.body)
    url = "https://core.invalid/core/v1/execution-media/#{job_id}"
    body = { "snapshot_id" => snapshot.fetch("snapshot_id"), "source" => source }
    bind = ->(payload, human, peer) {
      @http.post(url, "HTTP_AUTHORIZATION" => "Bearer #{human}", "puma.peercert" => peer,
        "CONTENT_TYPE" => "application/json", input: JSON.generate(payload))
    }
    human = api_token("core.library.read core.registry.use")
    assert_equal 404, @http.get("#{url}/original", "puma.peercert" => cert).status
    assert_equal 401, bind.call(body, human, nil).status
    assert_equal 401, bind.call(body, api_token("core.library.read"), cert).status
    assert_equal 401, bind.call(body, api_token("core.library.read core.registry.use", acr: "aal1"), cert).status
    assert_equal 409, bind.call(body.merge("source" => source.merge("sha256" => "a" * 64)), human, cert).status
    accepted = bind.call(body, human, cert)
    assert_equal 200, accepted.status, accepted.body
    assert_equal true, JSON.parse(accepted.body).fetch("native_source_authorized")
    assert_equal 200, bind.call(body, human, cert).status
    assert_equal 1, Core::NativeExecutionSource.where(job_id: job_id).count
    assert_equal 401, @http.get("#{url}/original").status
    original = @http.get("#{url}/original", "puma.peercert" => cert)
    assert_equal 200, original.status, original.body
    assert_equal PNG, original.body.b
    assert_equal source.fetch("sha256"), original["X-Booeluo-SHA256"]
    auth = { subject_issuer: @issuer, subject_id: "media-sub",
      revision_ids: snapshot.fetch("revisions").map { |r| r.fetch("id") }, job_id: job_id }
    check = ->(payload) {
      response = @http.post("https://core.invalid/core/v1/execution-authorization/check",
        "puma.peercert" => cert, "CONTENT_TYPE" => "application/json", input: JSON.generate(payload))
      assert_equal 200, response.status, response.body
      JSON.parse(response.body)
    }
    assert_equal false, check.call(auth).fetch("authorized")
    native = auth.merge(native_snapshot_id: snapshot.fetch("snapshot_id"), native_source: source)
    assert_equal true, check.call(native).fetch("native_source_authorized")
    assert_equal false, check.call(native.merge(native_source: source.merge("post_id" => post_id + 1))).fetch("authorized")
    assert_equal false, check.call(native.merge(revision_ids: [rev.id])).fetch("authorized")
    Post.where(id: post_id).update_all(status: "deleted")
    assert_equal 404, @http.get("#{url}/original", "puma.peercert" => cert).status
    assert_equal false, check.call(native).fetch("authorized")
  end

  def test_two_image_compare_slot_binding_and_batch_metadata
    boundary = "----CompareSlotBoundary"
    png_b = (PNG + "\x00".b).b
    c1 = @http.post("https://core.invalid/core/v1/ingestions",
      "HTTP_AUTHORIZATION" => "Bearer #{api_token('core.uploads.write')}",
      "HTTP_IDEMPOTENCY_KEY" => "cmp-a",
      "CONTENT_TYPE" => "multipart/form-data; boundary=#{boundary}",
      input: multipart_body(boundary, PNG, tags: "alpha_tag", rating: "safe"))
    c2 = @http.post("https://core.invalid/core/v1/ingestions",
      "HTTP_AUTHORIZATION" => "Bearer #{api_token('core.uploads.write')}",
      "HTTP_IDEMPOTENCY_KEY" => "cmp-b",
      "CONTENT_TYPE" => "multipart/form-data; boundary=#{boundary}",
      input: multipart_body(boundary, png_b, tags: "beta_tag", rating: "safe"))
    assert_equal 201, c1.status
    assert_equal 201, c2.status
    p1 = JSON.parse(c1.body).fetch("post_id")
    p2 = JSON.parse(c2.body).fetch("post_id")

    receipts = lambda do |query|
      response = @http.get("https://core.invalid/core/v1/ingestions?#{query}",
        "HTTP_AUTHORIZATION" => "Bearer #{api_token('core.library.read')}")
      assert_equal 200, response.status, response.body
      JSON.parse(response.body)
    end
    recent = receipts.call("limit=1")
    assert_equal 1, recent.fetch("items").size
    assert_equal recent.dig("items", 0, "ingestion_id"), recent.fetch("next")
    older = receipts.call("limit=1&before=#{recent.fetch('next')}")
    assert_nil older.fetch("next")
    assert_equal [p1, p2].sort, [recent, older].map { |r| r.dig("items", 0, "post_id") }.sort

    posts = lambda do |query|
      response = @http.get("https://core.invalid/core/v1/posts?#{query}",
        "HTTP_AUTHORIZATION" => "Bearer #{api_token('core.library.read')}")
      assert_equal 200, response.status, response.body
      JSON.parse(response.body)
    end
    PostVote.create!(user_id: @user.id, post_id: p1, score: 3)
    PostVote.create!(user_id: @user.id, post_id: p2, score: 1)
    favorites = posts.call("collection=favorites&limit=1")
    assert_equal [p1], favorites.fetch("items").pluck("id")
    assert_nil favorites.fetch("next")
    # Existing fixtures can have explicit IDs above the current sequence.
    first = posts.call("sort=newest&limit=1&after=#{p2 + 1}")
    assert_equal [p2], first.fetch("items").pluck("id")
    assert_equal p2.to_s, first.fetch("next")
    assert_equal p1, posts.call("limit=1&after=#{p2}").dig("items", 0, "id")
    assert_equal p2, posts.call("sort=oldest&limit=1&after=#{p1}").dig("items", 0, "id")

    # Batch analysis-sources with include_metadata returns width/height/rating/tags.
    meta_res = @http.post("https://core.invalid/core/v1/analysis-sources",
      "HTTP_AUTHORIZATION" => "Bearer #{api_token('core.library.read')}",
      "CONTENT_TYPE" => "application/json",
      input: JSON.generate(post_ids: [p1, p2], include_metadata: true))
    assert_equal 200, meta_res.status, meta_res.body
    meta_doc = JSON.parse(meta_res.body)
    assert_equal 2, meta_doc.fetch("items").size
    assert_equal ["alpha_tag"], meta_doc.dig("metadata", p1.to_s, "tags")
    assert_equal 20, meta_doc.dig("metadata", p1.to_s, "width")
    assert_equal 30, meta_doc.dig("metadata", p1.to_s, "height")

    src1, src2 = meta_doc.fetch("items")
    registry = Core::Registry.new(@user)
    _, conn = registry.create!(name: "CmpConn", kind: "connection", settings: {
      "protocol" => "https-json", "endpoint" => "https://example.invalid/v1", "credential_ref" => "security:fixture",
      "provider" => "openrouter", "dialect" => "openai_v1", "auth" => "bearer", "capabilities" => ["vision"] })
    _, model = registry.create!(name: "CmpModel", kind: "model", dependency_id: conn.id,
      settings: { "model_code" => "fixture", "capabilities" => ["vision"], "modalities" => ["text", "image"] })
    profile, rev = registry.create!(name: "CmpProfile", kind: "profile", settings: {},
      bindings: [{ "model_revision_id" => model.id, "role" => "compare", "priority" => 0 }])
    registry.activate!(profile.id, generation: 0, revision_id: rev.id)

    job_id = SecureRandom.uuid
    workload = "spiffe://security.example.internal/workload/backend"
    cert = OpenSSL::X509::Certificate.new
    cert.version = 2
    cert.serial = 2
    cert.subject = OpenSSL::X509::Name.parse("/CN=backend")
    cert.issuer = cert.subject
    cert.public_key = @key.public_key
    cert.not_before = Time.now - 60
    cert.not_after = Time.now + 3600
    ef = OpenSSL::X509::ExtensionFactory.new
    ef.subject_certificate = cert
    ef.issuer_certificate = cert
    cert.add_extension(ef.create_extension("subjectAltName", "URI:#{workload}"))
    cert.sign(@key, OpenSSL::Digest::SHA256.new)

    now = Time.now.to_i
    token = JWT.encode({ "iss" => @issuer, "sub" => "media-sub", "aud" => "core-execution", "iat" => now,
      "exp" => now + 45, "jti" => SecureRandom.uuid, "client_id" => "backend-fixture",
      "scope" => "core.registry.execute", "core_resource_id" => profile.id, "core_revision_id" => rev.id,
      "core_job_id" => job_id, "acr" => "aal2", "act" => { "sub" => workload } },
      @key, "RS256", kid: "media-kid", typ: "at+jwt")
    snap = JSON.parse(@http.post("https://core.invalid/core/v1/execution-snapshot",
      "HTTP_AUTHORIZATION" => "Bearer #{token}", "puma.peercert" => cert).body)
    human = api_token("core.library.read core.registry.use")

    bind_res = @http.post("https://core.invalid/core/v1/execution-media/#{job_id}",
      "HTTP_AUTHORIZATION" => "Bearer #{human}", "puma.peercert" => cert,
      "CONTENT_TYPE" => "application/json",
      input: JSON.generate(snapshot_id: snap.fetch("snapshot_id"), source: src1, secondary_source: src2))
    assert_equal 200, bind_res.status, bind_res.body
    assert_equal src2.fetch("post_id"), JSON.parse(bind_res.body).dig("secondary_source", "post_id")

    orig_sec = @http.get("https://core.invalid/core/v1/execution-media/#{job_id}/original?slot=secondary",
      "puma.peercert" => cert)
    assert_equal 200, orig_sec.status
    assert_equal png_b, orig_sec.body.b

    auth_payload = {
      subject_issuer: @issuer, subject_id: "media-sub",
      revision_ids: snap.fetch("revisions").map { |r| r.fetch("id") },
      job_id: job_id, native_snapshot_id: snap.fetch("snapshot_id"),
      native_source: src1, secondary_native_source: src2
    }
    check_res = @http.post("https://core.invalid/core/v1/execution-authorization/check",
      "puma.peercert" => cert, "CONTENT_TYPE" => "application/json", input: JSON.generate(auth_payload))
    assert_equal true, JSON.parse(check_res.body).fetch("authorized")

    # Deleting secondary post invalidates the two-image Compare authorization!
    @user.update_columns(level: User.get_user_level(:admin))
    change = ->(path, fields) {
      result = @http.post("https://core.invalid/core/v1/#{path}",
        "HTTP_AUTHORIZATION" => "Bearer #{api_token('core.library.write')}",
        "CONTENT_TYPE" => "application/json", input: JSON.generate(fields))
      assert_equal 200, result.status, result.body
      JSON.parse(result.body)
    }
    entry = change.call("posts/#{p2}/soft-delete", reason: "compare fixture", idempotency_key: "compare-delete")
    check_after = @http.post("https://core.invalid/core/v1/execution-authorization/check",
      "puma.peercert" => cert, "CONTENT_TYPE" => "application/json", input: JSON.generate(auth_payload))
    assert_equal false, JSON.parse(check_after.body).fetch("authorized")
    original = "https://core.invalid/core/v1/execution-media/#{job_id}/original"
    assert_equal 404, @http.get(original, "puma.peercert" => cert).status
    change.call("trash/#{p2}/restore", generation: entry.fetch("generation"))
    # Restoring the bytes cannot revive either half of the old grant.
    assert_equal 404, @http.get(original, "puma.peercert" => cert).status
    assert_equal 404, @http.get("#{original}?slot=secondary", "puma.peercert" => cert).status
    restored = @http.post("https://core.invalid/core/v1/execution-authorization/check",
      "puma.peercert" => cert, "CONTENT_TYPE" => "application/json", input: JSON.generate(auth_payload))
    assert_equal false, JSON.parse(restored.body).fetch("authorized")
  end

  private

  def library_post(tags, user: @user, **attributes)
    # Metadata-only fixture in the disposable database. Run normal tag
    # assignment on the existing row without publishing synthetic media.
    id = Post.insert!({
      user_id: user.id, ip_addr: "127.0.0.1", md5: SecureRandom.hex(16), file_ext: "png", rating: "s"
    }.merge(attributes), returning: [:id]).rows.first.first
    post = Post.find(id)
    post.update!(tags: tags, updater_user_id: user.id, updater_ip_addr: "127.0.0.1")
    post.reload
  end

  def library_read(path, subject: "media-sub")
    response = @http.get("https://core.invalid/core/v1#{path}",
      "HTTP_AUTHORIZATION" => "Bearer #{api_token('core.library.read', subject: subject)}")
    assert_equal 200, response.status, response.body
    JSON.parse(response.body)
  end

  def set_favorite(post, attributes, scope: "core.library.write")
    @http.post("https://core.invalid/core/v1/posts/#{post.id}/favorite",
      "HTTP_AUTHORIZATION" => "Bearer #{api_token(scope)}",
      "CONTENT_TYPE" => "application/json", input: JSON.generate(attributes))
  end

  def api_token(scope, subject: "media-sub", acr: "aal2")
    now = Time.now.to_i
    JWT.encode({
      "iss" => @issuer, "sub" => subject, "aud" => "core-api",
      "iat" => now, "exp" => now + 120, "jti" => SecureRandom.uuid,
      "client_id" => "frontend-gateway", "scope" => "openid #{scope}", "acr" => acr
    }, @key, "RS256", kid: "media-kid", typ: "at+jwt")
  end

  def multipart_body(boundary, bytes, tags:, rating:)
    parts = []
    parts << "--#{boundary}\r\nContent-Disposition: form-data; name=\"tags\"\r\n\r\n#{tags}\r\n"
    parts << "--#{boundary}\r\nContent-Disposition: form-data; name=\"rating\"\r\n\r\n#{rating}\r\n"
    parts << "--#{boundary}\r\nContent-Disposition: form-data; name=\"file\"; filename=\"sample.png\"\r\nContent-Type: image/png\r\n\r\n"
    parts.join.b + bytes.b + "\r\n--#{boundary}--\r\n".b
  end

  def worker_reply(role, request)
    @calls << role
    length = request.unpack1("N")
    header = JSON.parse(request.byteslice(4, length))
    header.merge!("status" => "ok", "at" => Time.now.to_i)
    if role == "decode"
      header.merge!("width" => 20, "height" => 30, "frames" => 1, "preview" => Base64.strict_encode64(JPEG),
        "preview_sha256" => Digest::SHA256.hexdigest(JPEG))
    end
    header
  end
end
