# Rails runner, synthetic core_acceptance database only. Stub the transport
# boundary, not the verdict checks, native publication, storage or retrieval.
require "minitest/autorun"
require "rack/mock"
require "stringio"

class CoreIngestionAcceptance < Minitest::Test
  PNG = Base64.strict_decode64("iVBORw0KGgoAAAANSUhEUgAAABQAAAAeCAIAAACjcKk8AAAAIklEQVR4nGP8//8/A7mAiWydo5pHNY9qHtU8qnlU8xDQDAA1eAM5pHzkHQAAAABJRU5ErkJggg==").freeze
  JPEG = Base64.strict_decode64("/9j/4AAQSkZJRgABAQAAAQABAAD/2wBDAAgGBgcGBQgHBwcJCQgKDBQNDAsLDBkSEw8UHRofHh0aHBwgJC4nICIsIxwcKDcpLDAxNDQ0Hyc5PTgyPC4zNDL/2wBDAQkJCQwLDBgNDRgyIRwhMjIyMjIyMjIyMjIyMjIyMjIyMjIyMjIyMjIyMjIyMjIyMjIyMjIyMjIyMjIyMjIyMjL/wAARCAAeABQDASIAAhEBAxEB/8QAFQABAQAAAAAAAAAAAAAAAAAAAAf/xAAUEAEAAAAAAAAAAAAAAAAAAAAA/8QAFAEBAAAAAAAAAAAAAAAAAAAAAP/EABQRAQAAAAAAAAAAAAAAAAAAAAD/2gAMAwEAAhEDEQA/AL+AAAAAAAD/2Q==").freeze

  def setup
    raise "Disposable database required" unless ActiveRecord::Base.connection_db_config.database == "core_acceptance"

    @db = ActiveRecord::Base.connection
    @db.begin_transaction(joinable: false)
    id = @db.select_value(<<~SQL)
      INSERT INTO users (name, name_normalized, password_hash, level)
        VALUES ('ingester', 'ingester', 'synthetic-disabled', 20) RETURNING id
    SQL
    @user = User.find(id)
    Core::Account.create!(user_id: id, state: "active")
    @token = Core::Session.issue!(@user)
    Thread.current["danbooru-user"] = @user
    Thread.current["danbooru-user_id"] = id
    Thread.current["danbooru-ip_addr"] = "192.0.2.71"
    ActiveRecord::Base.init_history
    @service = Core::IngestionPublication.new(user: @user, token: @token, ip: "192.0.2.71")
    @enabled = ENV["CORE_DIRECT_INGESTION"]
    ENV["CORE_DIRECT_INGESTION"] = "1"
    @configured = Core::IngestionWorkers.method(:configured?)
    @exchange = Core::IngestionWorkers.instance_method(:exchange)
    Core::IngestionWorkers.define_singleton_method(:configured?) { true }
    fixture = method(:worker_reply)
    Core::IngestionWorkers.define_method(:exchange) { |role, request| fixture.call(role, request) }
    @calls = []
  end

  def teardown
    if @configured
      Core::IngestionWorkers.define_singleton_method(:configured?, @configured)
      Core::IngestionWorkers.define_method(:exchange, @exchange)
      Core::IngestionWorkers.send(:private, :exchange)
      ENV["CORE_DIRECT_INGESTION"] = @enabled
    end
    %w[danbooru-user danbooru-user_id danbooru-ip_addr].each { |key| Thread.current[key] = nil }
    @db.rollback_transaction if @db&.transaction_open?
  end

  def test_native_publication_replay_and_immutable_bytes
    assert_raises(Core::IngestionGate::Unavailable) { Post.new.save!(validate: false) }
    op = upload
    assert_equal %w[scan decode scan], @calls
    assert_equal op.id, upload.id
    assert_equal 3, @calls.size
    assert_equal PNG, op.reload.original
    assert_equal JPEG, op.preview
    assert_equal Digest::SHA256.hexdigest(PNG), op.sha256
    assert_equal ["pending", @user.id, 20, 30, "synthetic"], op.post.attributes.values_at("status", "user_id", "width", "height", "cached_tags")
    assert_equal @user.id, op.post.tag_history.first.user_id
    assert_raises(Core::IngestionPublication::Conflict) { upload(tags: "changed") }
    assert_raises(Core::IngestionPublication::Conflict) { upload(data: JPEG) }
    assert_equal 1, Post.where(user_id: @user.id).count
    assert_raises(ActiveRecord::StatementInvalid) do
      @db.transaction(requires_new: true) { Core::Ingestion.where(id: op.id).update_all(original: JPEG) }
    end
    assert_raises(ActiveRecord::StatementInvalid) do
      @db.transaction(requires_new: true) { Core::Ingestion.where(id: op.id).delete_all }
    end
  end

  def test_no_partial_publication_on_dependency_failure_and_recoverable_retry
    @mutate = ->(r) { r["sha256"] = "0" * 64 if @calls.size == 3 }
    assert_raises(Core::IngestionGate::Unavailable) { upload }
    refute Post.exists?(user_id: @user.id)
    stage = Core::Ingestion.staged.find_by!(user_id: @user.id)
    assert_equal PNG, stage.original
    @mutate = nil
    assert_equal stage.id, upload.id
    assert_equal 6, @calls.size
  end

  def test_stale_or_invalid_verdict_and_bounded_queue
    @mutate = ->(r) { r["at"] -= 60 }
    assert_raises(Core::IngestionGate::Unavailable) { upload }
    @mutate = ->(r) { r["frames"] = 2 if r["role"] == "decode" }
    assert_raises(Core::IngestionGate::Unavailable) { upload }
    @mutate = ->(r) { r["width"] = 9000 if r["role"] == "decode" }
    3.times { |i| assert_raises(Core::IngestionGate::Unavailable) { upload(key: "other-#{i}") } }
    assert_raises(Core::IngestionPublication::Limited) { upload(key: "extra") }
    assert_equal 4, Core::Ingestion.staged.where(user_id: @user.id).count
    refute Post.exists?(user_id: @user.id)
  end

  def test_rejections_and_revocation_purge_stage
    [nil, "non-image", "a" * 1_048_577].each do |data|
      assert_raises(Core::IngestionWorkers::Rejected) { upload(data: data.to_s) }
    end
    assert_raises(Core::IngestionWorkers::Rejected) { upload(tags: "source:https://invalid.invalid") }
    assert_empty @calls
    @mutate = ->(r) { r["status"] = "rejected" }
    assert_raises(Core::IngestionWorkers::Rejected) { upload }
    assert_equal ["scan"], @calls
    @mutate = ->(r) { Core::Session.for_token(@token).delete_all if r["role"] == "decode" }
    assert_raises(Core::IngestionPublication::Forbidden) { upload }
    refute Core::Ingestion.exists?(user_id: @user.id)
    refute Post.exists?(user_id: @user.id)
  end

  def test_authorized_media_outlives_workers_but_respects_moderation
    post = upload.post
    ENV["CORE_DIRECT_INGESTION"] = "0"
    http = Rack::MockRequest.new(Rails.application)
    get = ->(url) { http.get("https://core.invalid#{url}", "REMOTE_ADDR" => "192.0.2.5") }
    assert_equal 404, get.call(post.file_url).status
    post.update_columns(status: "active")
    response = get.call(post.file_url)
    assert_equal 200, response.status
    assert_equal PNG, response.body.b
    assert_equal JPEG, get.call(post.preview_url).body.b
    post.update_columns(status: "deleted")
    assert_equal 404, get.call(post.file_url).status
  end

  private

  def upload(data: PNG, tags: "synthetic", key: "synthetic-retry")
    file = ActionDispatch::Http::UploadedFile.new(tempfile: StringIO.new(data), filename: "ignored.txt", type: "text/plain")
    @service.call(file: file, tags: tags, rating: "Safe", key: key)
  end

  def worker_reply(role, request)
    @calls << role
    length = request.unpack1("N")
    header = JSON.parse(request.byteslice(4, length))
    bytes = request.byteslice(length + 4..)
    assert_equal bytes.bytesize, header.fetch("size")
    assert_equal Digest::SHA256.hexdigest(bytes), header.fetch("sha256")
    header.merge!("status" => "ok", "at" => Time.now.to_i)
    if role == "decode"
      header.merge!("width" => 20, "height" => 30, "frames" => 1, "preview" => Base64.strict_encode64(JPEG),
        "preview_sha256" => Digest::SHA256.hexdigest(JPEG))
    end
    @mutate&.call(header)
    header
  end
end
