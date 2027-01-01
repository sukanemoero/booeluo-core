# Rails runner acceptance for the disposable PostgreSQL fixture.
require "minitest/autorun"
require "rack/mock"

class CoreRegistryAcceptance < Minitest::Test
  def setup
    unless ActiveRecord::Base.connection_db_config.database == "core_acceptance"
      raise "Core registry acceptance requires the disposable core_acceptance database"
    end

    @db = ActiveRecord::Base.connection
    @db.begin_transaction(joinable: false)
    # Cross-transaction tests commit their fixtures to the disposable DB.
    suffix = SecureRandom.hex(4)
    @owner = seed_user("registry-owner-#{suffix}")
    @reader = seed_user("registry-reader-#{suffix}")
    @registry = Core::Registry.new(@owner)
    @resolver = Core::Snapshot.new(@owner)
  end

  def teardown
    @db.rollback_transaction if @db&.transaction_open?
  end

  def test_resource_pause_is_a_generation_checked_transitive_hold
    connection, _, _, _, _, _, strategy, selected = graph
    assert_raises(ActiveRecord::RecordNotFound) do
      Core::Registry.new(@reader).set_paused!(connection.id, generation: 0, paused: true)
    end
    assert_raises(Core::Registry::Invalid) { @registry.set_paused!(connection.id, generation: 0, paused: "true") }
    @registry.set_paused!(connection.id, generation: 0, paused: true)
    assert_raises(ActiveRecord::RecordNotFound) { @resolver.active!(strategy.id) }
    assert_raises(ActiveRecord::RecordNotFound) { @resolver.use!([selected.id], lock: true) }
    assert_equal selected.id, @resolver.revision!(strategy.id, selected.id).first.id
    assert_equal 1, @registry.set_paused!(connection.id, generation: 1, paused: true).generation
    assert_raises(Core::Registry::Stale) { @registry.set_paused!(connection.id, generation: 0, paused: false) }
    @registry.set_paused!(connection.id, generation: 1, paused: false)
    assert_equal selected.id, @resolver.active!(strategy.id).first.id
    assert_equal %w[create pause resume], Core::AuditEvent.where(resource_id: connection.id).order(:id).pluck(:action)
    assert_equal %w[resource.paused resource.resumed], Core::AuthzOutboxEvent.where(resource_id: connection.id).order(:id).pluck(:event_type)
  end

  def test_snapshot_keeps_pins_when_the_catalog_changes
    connection, original, model, _, _, _, strategy, selected = graph
    assert_raises(Core::Registry::Stale) do
      @registry.activate!(strategy.id, generation: 0, revision_id: selected.id)
    end
    assert_raises(Core::Registry::Invalid) do
      @registry.revise!(connection.id, generation: 0, settings: connection_settings("replacement"))
    end
    owned_ref = original.settings.fetch("credential_ref")
    _, replacement = @registry.revise!(connection.id, generation: 0,
      settings: connection_settings.merge("credential_ref" => owned_ref))
    @registry.activate!(connection.id, generation: 1, revision_id: replacement.id)
    _, replacement_model = @registry.revise!(model.id, generation: 0, settings: { "model_code" => "new" },
      dependency_id: replacement.id)
    @registry.activate!(model.id, generation: 1, revision_id: replacement_model.id)

    snapshot = Core::Snapshot.payload(@resolver.active!(strategy.id), endpoint: false)
    assert_equal selected.id, snapshot.fetch(:revision_id)
    assert_equal %w[strategy profile model connection], snapshot.fetch(:revisions).pluck(:kind)
    assert_equal original.id, snapshot.fetch(:revisions).last.fetch(:id)
    refute_includes snapshot.to_json, "security:"
    refute_includes snapshot.to_json, "provider.invalid"
    assert_raises(FrozenError) { snapshot.fetch(:revisions).last.fetch(:settings)["protocol"] = "changed" }

    assert_raises(Core::Registry::InUse) { @registry.archive!(connection.id, generation: 2) }
    assert_equal original.id, @resolver.active!(strategy.id).last.id
    @registry.archive!(strategy.id, generation: 1)
    @registry.archive!(model.id, generation: 2)
    @registry.archive!(connection.id, generation: 2)
    assert_raises(ActiveRecord::RecordNotFound) { @resolver.active!(strategy.id) }
    complete_history = @resolver.revision!(strategy.id, selected.id)
    assert_equal original.id, complete_history.last.id
    assert_equal %w[create revise activate archive],
      Core::AuditEvent.where(resource_id: connection.id).order(:generation).pluck(:action)
  end

  def test_live_impact_deduplicates_optional_roles_and_keeps_paused_bindings
    connection, pin = @registry.create!(name: "Provider", kind: "connection", settings: connection_settings)
    @registry.activate!(connection.id, generation: 0, revision_id: pin.id)
    vision, rating = %w[Vision Rating].map do |name|
      resource, revision = @registry.create!(kind: "model", name: name, dependency_id: pin.id,
        settings: { "model_code" => name.downcase })
      @registry.activate!(resource.id, generation: 0, revision_id: revision.id)
    end
    profile, revision = @registry.create!(kind: "profile", name: "Analysis", settings: {},
      bindings: [
        { "role" => "primary", "priority" => 0, "model_revision_id" => vision.active_revision_id },
        { "role" => "vision", "priority" => 0, "model_revision_id" => vision.active_revision_id },
        { "role" => "content_rating", "priority" => 0, "model_revision_id" => rating.active_revision_id,
          "required" => false }
      ])
    profile = @registry.activate!(profile.id, generation: 0, revision_id: revision.id)
    expected = [vision, rating, profile].map do |r|
      { resource_id: r.id, revision_id: r.active_revision_id, kind: r.kind, name: r.name, depth: r == profile ? 2 : 1 }
    end
    assert_equal({ resource_id: connection.id, generation: 1, complete: true, blocked: false, affected: expected },
      @registry.impact(connection.id, action: "pause"))
    assert_equal expected, @registry.impact(connection.id, action: "archive").fetch(:affected)
    [vision, rating].each do |model|
      assert_equal [expected.last.merge(depth: 1)], @registry.impact(model.id, action: "pause").fetch(:affected)
    end
    [connection, vision].each { |r| grant(r, "view") }
    reader = Core::Registry.new(@reader)
    partial = reader.impact(connection.id, action: "archive")
    refute partial.fetch(:complete)
    assert_equal [expected.first], partial.fetch(:affected)
    assert_raises(ActiveRecord::RecordNotFound) { reader.archive!(connection.id, generation: 2) }
    grant(profile, "view")
    permissions = reader.effective_permissions_for(profile.id)
    refute permissions.fetch(:dependencies_complete)
    assert_equal [vision.id], permissions.fetch(:dependencies).pluck(:resource_id)
    @registry.set_paused!(rating.id, generation: 1, paused: true)
    assert_raises(ActiveRecord::RecordNotFound) { @resolver.active!(profile.id) }
    assert @registry.impact(profile.id, action: "activate", revision_id: revision.id).fetch(:blocked)
    assert_equal vision.active_revision_id, @resolver.active!(vision.id).first.id
    refute @registry.impact(rating.id, action: "resume").fetch(:blocked)
    @registry.set_paused!(profile.id, generation: 2, paused: true)
    assert_raises(Core::Registry::InUse) { @registry.archive!(rating.id, generation: 2) }
    assert_raises(Core::Registry::InUse) { @registry.archive!(connection.id, generation: 2) }
    refute @registry.impact(profile.id, action: "archive").fetch(:blocked)
    @registry.archive!(profile.id, generation: 3)
    assert_empty @registry.impact(rating.id, action: "archive").fetch(:affected)
    @registry.archive!(rating.id, generation: 2)
    assert_equal [expected.first], @registry.impact(connection.id, action: "archive").fetch(:affected)
  end

  def test_preview_limit_does_not_limit_archive_protection
    connection, pin = @registry.create!(name: "Provider", kind: "connection", settings: connection_settings)
    count = Core::RegistryImpact::MAX_AFFECTED + 1
    ids = Core::Resource.insert_all!(Array.new(count) { |i| { owner_id: @owner.id, name: "M#{i}", kind: "model" } },
      returning: [:id]).rows.flatten
    Core::Revision.insert_all!(ids.map do |id|
      { resource_id: id, kind: "model", settings: { "model_code" => "demo" }, created_by: @owner.id, dependency_id: pin.id }
    end)
    Core::Resource.where(id: ids).update_all(<<~SQL)
      active_revision_id = (SELECT id FROM core_revisions WHERE resource_id = core_resources.id), generation = 1
    SQL
    preview = @registry.impact(connection.id, action: "archive")
    refute preview.fetch(:complete)
    assert preview.fetch(:blocked)
    assert_equal ids.sort.take(count - 1), preview.fetch(:affected).pluck(:resource_id)
    assert_raises(Core::Registry::InUse) { @registry.archive!(connection.id, generation: 0) }
  end

  def test_old_model_pin_only_lives_while_selected_by_a_live_strategy
    connection, old, model, original, profile, pinned, strategy, selected = graph
    other, replacement = @registry.create!(kind: "connection", name: "Other", settings: connection_settings)
    _, new_model = @registry.revise!(model.id, generation: 0, dependency_id: replacement.id,
      settings: { "model_code" => "other" })
    @registry.activate!(model.id, generation: 1, revision_id: new_model.id)
    _, new_profile = @registry.revise!(profile.id, generation: 0, settings: {},
      bindings: [{ "role" => "primary", "priority" => 0, "model_revision_id" => new_model.id }])
    @registry.activate!(profile.id, generation: 1, revision_id: new_profile.id)
    @registry.create!(kind: "model", name: "Draft", dependency_id: old.id, settings: { "model_code" => "draft" })
    before = @registry.impact(connection.id, action: "archive")
    assert_equal [original.id, pinned.id, selected.id], before.fetch(:affected).pluck(:revision_id)
    assert_equal [1, 2, 3], before.fetch(:affected).pluck(:depth)
    assert before.fetch(:blocked)
    assert_equal [new_model.id, new_profile.id], @registry.impact(other.id, action: "archive").fetch(:affected).pluck(:revision_id)
    assert_raises(Core::Registry::InUse) { @registry.archive!(connection.id, generation: 0) }
    @registry.archive!(strategy.id, generation: 1)
    assert_empty @registry.impact(connection.id, action: "archive").fetch(:affected)
    @registry.archive!(connection.id, generation: 0)
    assert_equal replacement.id, @resolver.active!(profile.id).last.id
    assert_equal old.id, @resolver.revision!(strategy.id, selected.id).last.id
  end

  def test_impact_redacts_hidden_paths_and_still_guards_the_write
    connection, _, model, _, profile, _, strategy, _ = graph
    reader = Core::Registry.new(@reader)
    grant(connection, "use")
    assert_raises(ActiveRecord::RecordNotFound) { reader.impact(connection.id, action: "archive") }
    [connection, profile, strategy].each { |r| grant(r, "view") }
    grant(connection, "delete")
    generation = connection.reload.generation
    assert_equal({ resource_id: connection.id, generation: generation, complete: false, blocked: true, affected: [] },
      reader.impact(connection.id, action: "archive"))
    assert_raises(Core::Registry::InUse) { reader.archive!(connection.id, generation: generation) }
    assert_nil connection.reload.archived_at
    assert_equal generation, connection.generation
    refute Core::AuthzOutboxEvent.exists?(resource_id: connection.id, event_type: "resource.archived")
    refute Core::AuditEvent.exists?(resource_id: connection.id, action: "archive")
    grant(model, "view")
    assert reader.impact(connection.id, action: "archive").fetch(:complete)
    Core::Account.find(@reader.id).update!(state: "suspended")
    assert_raises(ActiveRecord::RecordNotFound) { reader.impact(connection.id, action: "archive") }
  end

  def test_archive_serializes_with_another_actors_activation
    fixtures = 2.times.map do |i|
      connection, pin = @registry.create!(name: "Source #{i}", kind: "connection", settings: connection_settings)
      grant(connection, "use")
      model, candidate = Core::Registry.new(@reader).create!(kind: "model", name: "Model #{i}",
        dependency_id: pin.id, settings: { "model_code" => "synthetic" })
      refute @registry.impact(connection.id, action: "archive").fetch(:blocked)
      [connection, model, candidate]
    end
    @db.commit_transaction
    fixtures.each_with_index do |(connection, model, candidate), index|
      activate = -> { Core::Registry.new(@reader).activate!(model.id, generation: 0, revision_id: candidate.id) }
      archive = -> { @registry.archive!(connection.id, generation: 1) }
      if index.zero?
        assert_equal Core::Registry::InUse, competing_write(activate, archive)
        assert_nil connection.reload.archived_at
        assert_equal candidate.id, model.reload.active_revision_id
      else
        assert_equal ActiveRecord::RecordNotFound, competing_write(archive, activate)
        assert connection.reload.archived_at
        assert_nil model.reload.active_revision_id
      end
    end
  end

  def test_typed_config_and_database_sealing
    connection, connection_revision, _, model_revision, profile, profile_revision, _, strategy_revision = graph
    assert_equal 8, connection_revision.settings.fetch("connect_timeout_seconds")
    assert_equal 2, strategy_revision.settings.fetch("max_attempts")
    assert_raises(Core::Registry::Invalid) do
      @registry.revise!(connection.id, generation: 0,
        settings: connection_settings.merge("endpoint" => "https://synthetic@provider.invalid/v1"))
    end
    assert_raises(Core::Registry::Invalid) do
      @registry.create!(name: "Invalid model", kind: "model", dependency_id: connection_revision.id,
        settings: { "model_code" => "synthetic", "context_window" => 32, "max_output_tokens" => 33 })
    end
    params = { settings: { "overrides" => { "max_output_tokens" => 65 } },
      bindings: [{ "model_revision_id" => model_revision.id, "role" => "primary", "priority" => 0 }] }
    assert_raises(Core::Registry::Invalid) { @registry.revise!(profile.id, generation: 0, **params) }
    assert_raises(Core::Registry::Invalid) do
      @registry.revise!(profile.id, generation: 0, settings: {}, bindings: params.fetch(:bindings) * 17)
    end
    assert_equal 0, profile.reload.generation
    assert_equal 1, Core::Revision.where(resource_id: profile.id).count

    assert_db_rejected do
      Core::ProfileBinding.create!(profile_revision_id: profile_revision.id,
        model_revision_id: model_revision.id, role: "late", priority: 0)
    end
    assert_db_rejected do
      Core::Revision.create!(resource_id: profile.id, kind: "profile", settings: {}, created_by: @owner.id)
    end
    assert_db_rejected { connection.update!(name: "Renamed") }
    assert_db_rejected { connection_revision.update!(settings: {}) }
    @db.execute("SET CONSTRAINTS ALL IMMEDIATE")
    assert_equal 1, Core::ProfileBinding.where(profile_revision_id: profile_revision.id).count
  end

  def test_connection_endpoint_policy_contract
    %w[public private_approved].each do |policy|
      config = connection_settings.merge("endpoint_policy" => policy)
      assert_equal config, Core::RegistryConfig.validate!("connection", config)
    end
    assert_raises(Core::Registry::Invalid) do
      Core::RegistryConfig.validate!("connection", connection_settings.merge("endpoint_policy" => "unknown"))
    end
    previous = ENV["CORE_ALLOW_LOOPBACK_HTTP"]
    begin
      ENV["CORE_ALLOW_LOOPBACK_HTTP"] = "1"
      config = { "protocol" => "http-json", "endpoint" => "http://127.0.0.1:11434" }
      assert_equal config, Core::RegistryConfig.validate!("connection", config)
      assert_raises(Core::Registry::Invalid) do
        Core::RegistryConfig.validate!("connection", config.merge("endpoint_policy" => "public"))
      end
    ensure
      ENV["CORE_ALLOW_LOOPBACK_HTTP"] = previous
    end
  end

  def test_ollama_native_connection_validation
    config = connection_settings.merge("endpoint" => "https://ollama.invalid", "provider" => "ollama",
      "dialect" => "ollama_native", "capabilities" => %w[vision embeddings])
    assert_equal config, Core::RegistryConfig.validate!("connection", config)
    [
      { "endpoint" => "https://ollama.invalid/api/" },
      { "endpoint" => "https://ollama.invalid/v1" },
      { "provider" => "openrouter" },
      { "auth" => "api_key_header" },
      { "capabilities" => %w[rerank] },
      { "zero_data_retention" => true }
    ].each do |patch|
      assert_raises(Core::Registry::Invalid) { Core::RegistryConfig.validate!("connection", config.merge(patch)) }
    end
  end

  def test_model_routing_narrows_connection_policy_and_accepts_provider_tags
    _, connection = @registry.create!(name: "Router", kind: "connection",
      settings: connection_settings.merge(
        "provider" => "openrouter",
        "zero_data_retention" => true,
        "routing" => { "only" => ["venice/fp8", "google-ai-studio"], "require_parameters" => true, "data_collection" => "deny" }
      ))
    settings = {
      "model_code" => "qwen/demo:free",
      "routing" => { "only" => ["venice/fp8"] },
      "pricing" => { "input_per_1m_usd" => 0.04, "image_per_1m_usd" => 0.45 }
    }
    _, revision = @registry.create!(name: "Tagged model", kind: "model",
      dependency_id: connection.id, settings: settings)
    assert_equal settings, revision.settings
    assert_equal settings["routing"], Core::RegistryConfig.public_settings("model", revision.settings)["routing"]
    [
      { "only" => ["unapproved"] },
      { "only" => ["venice/fp8", "venice/fp8"] },
      { "only" => [] },
      { "zdr" => false },
      { "require_parameters" => false },
      { "data_collection" => "allow" },
      { "allow_fallbacks" => true }
    ].each do |routing|
      assert_raises(Core::Registry::Invalid) do
        @registry.create!(name: "Invalid route", kind: "model", dependency_id: connection.id,
          settings: settings.merge("routing" => routing))
      end
    end
    assert_raises(Core::Registry::Invalid) do
      Core::RegistryConfig.validate!("model", { "model_code" => "invalid id" })
    end
    assert_equal "qwen3:8b", Core::RegistryConfig.validate!("model", { "model_code" => "qwen3:8b" })["model_code"]
  end

  def test_permissions_are_exact_and_transitive
    connection, _, model, _, profile, _, strategy, _ = graph
    [strategy, profile, model].each { |resource| grant(resource, "use") }
    resolver = Core::Snapshot.new(@reader)
    assert_raises(ActiveRecord::RecordNotFound) { resolver.active!(strategy.id) }
    grant(connection, "use")
    assert_equal 4, resolver.active!(strategy.id).length
    assert_raises(ActiveRecord::RecordNotFound) { resolver.active!(strategy.id, permission: "view") }

    group = Core::Group.create!(name: "registry-readers")
    membership = Core::Membership.create!(group_id: group.id, user_id: @reader.id)
    [strategy, profile, model, connection].each do |resource|
      @registry.change_grant!(resource.id, generation: resource.reload.generation, permission: "view", group_id: group.id)
    end
    assert_equal 4, resolver.active!(strategy.id, permission: "view").length
    membership.destroy!
    assert_raises(ActiveRecord::RecordNotFound) { resolver.active!(strategy.id, permission: "view") }

    Core::Account.find(@reader.id).update!(state: "suspended")
    assert_raises(ActiveRecord::RecordNotFound) { resolver.active!(strategy.id) }
  end

  def test_snapshot_includes_the_entire_maximum_sized_graph
    bindings = 16.times.map do |index|
      _, connection = @registry.create!(name: "Provider #{index}", kind: "connection", settings: connection_settings)
      _, model = @registry.create!(name: "Model #{index}", kind: "model",
        settings: { "model_code" => "synthetic-#{index}" }, dependency_id: connection.id)
      { "model_revision_id" => model.id, "role" => "primary", "priority" => index }
    end
    _, profile = @registry.create!(name: "Profile", kind: "profile", settings: {}, bindings: bindings)
    strategy, revision = @registry.create!(name: "Strategy", kind: "strategy", dependency_id: profile.id,
      settings: { "semantics_version" => 1, "timeout_seconds" => 20, "selection" => "primary_only" })
    @registry.activate!(strategy.id, generation: 0, revision_id: revision.id)

    @resolver.active!(strategy.id)
    queries = 0
    count = lambda do |_, _, _, _, payload|
      queries += 1 if payload[:sql].lstrip.start_with?("WITH RECURSIVE")
    end
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    snapshot = ActiveSupport::Notifications.subscribed(count, "sql.active_record") do
      payload = nil
      Core::Revision.uncached do
        10.times { payload = Core::Snapshot.payload(@resolver.active!(strategy.id), endpoint: false) }
      end
      payload
    end
    per_snapshot_ms = (Process.clock_gettime(Process::CLOCK_MONOTONIC) - started) * 100
    puts format("Synthetic warm 34-node snapshots: %d graph statements / 10 requests, %.2f ms average.",
      queries, per_snapshot_ms)
    assert_equal 10, queries
    assert_equal 34, snapshot.fetch(:revisions).length
    assert_equal bindings, snapshot.fetch(:revisions).second.fetch(:bindings)
  end

  def test_cross_transaction_profile_bindings_cannot_attach
    _, _, _, model, _, _, _, _ = graph
    profile = Core::Resource.create!(owner_id: @owner.id, name: "Seal fixture", kind: "profile")
    revision_id = @db.select_value("SELECT nextval(pg_get_serial_sequence('core_revisions', 'id'))")
    @db.commit_transaction

    staged = Queue.new
    resume = Queue.new
    writer = Thread.new do
      Core::ProfileBinding.transaction do
        Core::ProfileBinding.create!(profile_revision_id: revision_id, model_revision_id: model.id,
          role: "late", priority: 0)
        staged << true
        resume.pop
        Core::ProfileBinding.with_connection do |connection|
          connection.execute("SET CONSTRAINTS core_binding_transaction IMMEDIATE")
        end
      end
    rescue ActiveRecord::StatementInvalid => error
      error.message
    end
    assert staged.pop(timeout: 5), "competing binding did not stage"

    Core::Revision.transaction do
      Core::ProfileBinding.create!(profile_revision_id: revision_id, model_revision_id: model.id,
        role: "primary", priority: 0)
      Core::Revision.create!(id: revision_id, resource_id: profile.id, kind: "profile",
        settings: {}, created_by: @owner.id)
    end
    resume << true
    assert_match(/bindings must be written with their profile revision/, writer.value)
    assert_equal ["primary"], Core::ProfileBinding.where(profile_revision_id: revision_id).pluck(:role)
  ensure
    resume << true if writer&.alive?
  end

  def test_portable_export_and_atomic_idempotent_import
    _, original, _, _, _, _, strategy, _ = graph
    exporter = Core::RegistryTransfer.new(@owner)
    document = exporter.export!(resource_id: strategy.id)
    refute_includes document.to_json, "security:"
    refute_includes document.to_json, "credential_ref"
    args = { source: "synthetic-backend", document: document, approved_owner_id: @reader.id,
      credential_refs: { original.id.to_s => "security:approved_import" } }

    importer = Core::RegistryTransfer.new(@reader)
    assert_equal({ "validated_revisions" => 4 }, importer.import!(**args, dry_run: true))
    assert_empty Core::Resource.where(owner_id: @reader.id)

    imported = importer.import!(**args)
    assert_equal imported, importer.import!(**args)
    assert_equal 4, Core::Resource.where(owner_id: @reader.id, active_revision_id: nil).count
    original_model = document.fetch("revisions").find { |row| row["kind"] == "model" }
    local_model = Core::Revision.find(imported.fetch(original_model.fetch("source_revision_id")).fetch("revision_id"))
    assert_equal imported.fetch(original.id.to_s).fetch("revision_id"), local_model.dependency_id

    changed = document.deep_dup
    changed.fetch("revisions").last.fetch("settings")["timeout_seconds"] = 10
    assert_raises(Core::Registry::Stale) { importer.import!(**args, document: changed) }
    invalid = document.deep_dup
    invalid.fetch("revisions").last["dependency_source_revision_id"] = "unknown"
    assert_raises(ActiveRecord::RecordNotFound) do
      importer.import!(**args, source: "second-backend", document: invalid,
        credential_refs: { original.id.to_s => "security:approved_import_rollback" })
    end
    refute Core::RegistryTransfer::ResourceMapping.exists?(source: "second-backend")
    assert_equal 4, Core::Resource.where(owner_id: @reader.id).count

    # Duplicate approved credential_ref across another source must fail uniquely and roll back atomically.
    assert_raises(ActiveRecord::RecordNotUnique) do
      importer.import!(**args, source: "duplicate-cred-backend")
    end
    refute Core::RegistryTransfer::ResourceMapping.exists?(source: "duplicate-cred-backend")
    assert_equal 4, Core::Resource.where(owner_id: @reader.id).count
  end

  def test_runtime_context_requires_workload_and_live_graph_without_redeeming
    connection, initial, model, _, profile, revision, _, _ = graph
    @registry.activate!(profile.id, generation: 0, revision_id: revision.id)
    [@owner, @reader].zip(%w[owner reader]).each do |actor, subject|
      Core::Identity.create!(user_id: actor.id, issuer: "https://issuer.invalid", subject: subject)
    end
    oidc_constructor = Core::Oidc.method(:new)
    access_token = Core::Oidc.instance_method(:access_token)
    Core::Oidc.define_singleton_method(:new) { allocate }
    Core::Oidc.define_method(:access_token) do |token, scope:|
      raise Core::Oidc::Error unless scope == "core.registry.use" && %w[owner reader].include?(token)
      { "iss" => "https://issuer.invalid", "sub" => token, "iat" => Time.now.to_i }
    end
    cert = OpenSSL::X509::Certificate.new
    ef = OpenSSL::X509::ExtensionFactory.new
    ef.subject_certificate = cert
    ef.issuer_certificate = cert
    cert.add_extension(ef.create_extension("subjectAltName", "URI:#{Core::ExecutionGrant.allowed_act_subs.first}"))
    request = lambda do |token, peer, resource = profile.id, rev = revision.id|
      Rack::MockRequest.new(Rails.application).get("https://core.invalid/core/v1/runtime-context/#{resource}/#{rev}",
        "HTTP_AUTHORIZATION" => "Bearer #{token}", "REMOTE_ADDR" => "192.0.2.10", "puma.peercert" => peer)
    end
    before = Core::ExecutionRedemption.count
    assert_equal 401, request.call("owner", nil).status
    assert_equal 401, request.call("wrong-scope", cert).status
    assert_equal 404, request.call("reader", cert).status
    res = request.call("owner", cert)
    assert_equal 200, res.status, res.body
    value = JSON.parse(res.body)
    assert_equal %w[effective_bindings kind resource_id revision_id revisions schema_version], value.keys.sort
    assert_equal revision.id, value.fetch("revision_id")
    assert_equal [initial.id], value.fetch("revisions").select { |r| r["kind"] == "connection" }.pluck("id")
    assert_equal 0.3, value.fetch("effective_bindings").first.dig("effective_parameters", "temperature")
    assert_equal "no-store", res["Cache-Control"]
    assert_equal 409, request.call("owner", cert, profile.id, revision.id + 1).status
    grant(profile, "view")
    [profile, model].each { |r| grant(r, "use") }
    assert_equal 404, request.call("reader", cert).status
    grant(connection, "use")
    assert_equal 200, request.call("reader", cert).status
    archive_legacy_dependency(connection)
    assert_equal 404, request.call("owner", cert).status
    assert_equal before, Core::ExecutionRedemption.count
  ensure
    Core::Oidc.define_method(:access_token, access_token) if access_token
    Core::Oidc.define_singleton_method(:new, oidc_constructor) if oidc_constructor
  end

  def test_personal_analysis_profile_is_pinned_isolated_and_revocable
    connection, _, model, model_revision, profile, revision, strategy, strategy_revision = graph
    @registry.activate!(profile.id, generation: 0, revision_id: revision.id)
    owner = Core::AnalysisPreferences.new(@owner)
    reader = Core::AnalysisPreferences.new(@reader)
    assert_equal({ generation: 0, state: "unset", profile: nil }, owner.read)
    args = { generation: 0, resource_id: profile.id, revision_id: revision.id }
    assert_raises(ActiveRecord::RecordNotFound) { reader.update!(**args) }
    [profile, model].each { |resource| grant(resource, "use") }
    grant(profile, "view")
    assert_raises(ActiveRecord::RecordNotFound) { reader.update!(**args) }
    grant(connection, "use")
    assert_raises(ActiveRecord::RecordNotFound) do
      owner.update!(generation: 0, resource_id: strategy.id, revision_id: strategy_revision.id)
    end
    assert_raises(Core::Registry::Invalid) { owner.update!(**args.merge(revision_id: nil)) }
    saved = owner.update!(**args)
    assert_equal({ generation: 1, state: "ready", profile: { resource_id: profile.id, revision_id: revision.id, name: "Profile" } }, saved)
    assert_equal saved, owner.update!(**args.merge(generation: 1))
    assert_raises(Core::Registry::Stale) { owner.update!(**args) }
    assert_equal "unset", reader.read.fetch(:state)
    assert_equal "ready", reader.update!(**args).fetch(:state)
    _, newer = @registry.revise!(profile.id, generation: profile.reload.generation, settings: {},
      bindings: [{ "model_revision_id" => model_revision.id, "role" => "primary", "priority" => 0 }])
    @registry.activate!(profile.id, generation: profile.reload.generation, revision_id: newer.id)
    assert_equal({ generation: 1, state: "stale", profile: nil }, owner.read)
    assert_raises(Core::Registry::Stale) { owner.update!(**args.merge(generation: 1)) }
    assert_equal newer.id, owner.update!(**args.merge(generation: 1, revision_id: newer.id)).dig(:profile, :revision_id)
    archive_legacy_dependency(connection)
    assert_equal({ generation: 2, state: "unavailable", profile: nil }, owner.read)
    assert_equal({ generation: 1, state: "unavailable", profile: nil }, reader.read)
    assert_equal({ generation: 2, state: "unset", profile: nil }, reader.update!(generation: 1, resource_id: nil, revision_id: nil))
    assert_equal "unavailable", owner.read.fetch(:state)
    Core::Account.find(@reader.id).update!(state: "suspended")
    assert_raises(ActiveRecord::RecordNotFound) { reader.read }
  end

  def test_personal_analysis_profile_http_scope_and_body
    _, _, _, _, profile, revision, _, _ = graph
    @registry.activate!(profile.id, generation: 0, revision_id: revision.id)
    [@owner, @reader].zip(%w[owner reader]).each do |actor, subject|
      Core::Identity.create!(user_id: actor.id, issuer: "https://issuer.invalid", subject: subject)
    end
    oidc_constructor = Core::Oidc.method(:new)
    access_token = Core::Oidc.instance_method(:access_token)
    Core::Oidc.define_singleton_method(:new) { allocate }
    Core::Oidc.define_method(:access_token) do |token, scope:|
      raise Core::Oidc::Error unless scope == "core.registry.use" && %w[owner reader].include?(token)
      { "iss" => "https://issuer.invalid", "sub" => token, "iat" => Time.now.to_i }
    end
    path = "/me/analysis-profile"
    write = lambda do |body, token = "owner"|
      Rack::MockRequest.new(Rails.application).post("https://core.invalid/core/v1#{path}",
        "HTTP_AUTHORIZATION" => "Bearer #{token}", "REMOTE_ADDR" => "192.0.2.10",
        "CONTENT_TYPE" => "application/json", input: JSON.generate(body))
    end
    input = { generation: 0, resource_id: profile.id, revision_id: revision.id }
    assert_equal 401, api_get(path).status
    assert_equal 422, write.call(input.merge(user_id: @reader.id)).status
    assert_equal 404, write.call(input, "reader").status
    response = write.call(input)
    assert_equal 200, response.status, response.body
    assert_equal "no-store", response["Cache-Control"]
    assert_equal revision.id, JSON.parse(response.body).dig("profile", "revision_id")
    assert_equal "unset", JSON.parse(api_get(path, token: "reader").body).fetch("state")
    assert_equal 409, write.call(input).status
    assert_equal 422, api_get(path + "?user_id=#{@reader.id}", token: "owner").status
    assert_equal 200, write.call({ generation: 1, resource_id: nil, revision_id: nil }).status
  ensure
    Core::Oidc.define_method(:access_token, access_token) if access_token
    Core::Oidc.define_singleton_method(:new, oidc_constructor) if oidc_constructor
  end

  def test_http_impact_scope_revision_and_archive_guard
    connection, initial, model, _, profile, _, strategy, _ = graph
    Core::Identity.create!(user_id: @owner.id, issuer: "https://issuer.invalid", subject: "registry-owner")
    oidc_constructor = Core::Oidc.method(:new)
    access_token = Core::Oidc.instance_method(:access_token)
    Core::Oidc.define_singleton_method(:new) { allocate }
    Core::Oidc.define_method(:access_token) do |token, scope:|
      raise Core::Oidc::Error unless token == scope

      { "iss" => "https://issuer.invalid", "sub" => "registry-owner", "iat" => Time.now.to_i }
    end
    path = "/resources/#{connection.id}"
    preview = "#{path}/impact"
    assert_equal 401, api_get("#{preview}?action=archive", token: "core.registry.use").status
    ["", "?action=delete", "?action=activate", "?action=pause&revision_id=0", "?action=activate&revision_id=#{2**53}",
      "?action=archive&other=1"].each do |query|
      assert_equal 422, api_get(preview + query).status, query
    end
    assert_equal 404, api_get("#{preview}?action=activate&revision_id=#{strategy.reload.active_revision_id}").status
    res = api_get("#{preview}?action=archive")
    assert_equal 200, res.status, res.body
    assert_equal "no-store", res["Cache-Control"]
    impact = JSON.parse(res.body)
    assert_equal %w[affected blocked complete generation resource_id], impact.keys.sort
    assert impact.fetch("blocked")
    assert impact.fetch("complete")
    assert_equal [model.id, profile.id, strategy.id], impact.fetch("affected").pluck("resource_id")
    assert_equal %w[depth kind name resource_id revision_id], impact.fetch("affected").first.keys.sort
    archive = lambda do |generation, token|
      Rack::MockRequest.new(Rails.application).post("https://core.invalid/core/v1#{path}/archive",
        "HTTP_AUTHORIZATION" => "Bearer #{token}", "REMOTE_ADDR" => "192.0.2.10",
        "CONTENT_TYPE" => "application/json", input: JSON.generate(generation: generation))
    end
    assert_equal 401, archive.call(0, "core.registry.read").status
    rejected = archive.call(0, "core.registry.write")
    assert_equal 409, rejected.status
    assert_equal({ "error" => { "code" => "resource_in_use" } }, JSON.parse(rejected.body))

    @registry.activate!(connection.id, generation: 0, revision_id: initial.id)
    _, draft = @registry.revise!(connection.id, generation: 1, settings: connection_settings.merge(
      "credential_ref" => initial.settings.fetch("credential_ref"), "enabled" => false, "budget_usd_daily" => 3))
    assert_equal initial.id, JSON.parse(api_get(path).body).fetch("active_revision_id")
    history = JSON.parse(api_get("#{path}/revisions").body).fetch("items")
    assert_equal [[initial.id, true], [draft.id, false]], history.map { |row| row.values_at("id", "is_active") }
    activation = JSON.parse(api_get("#{preview}?action=activate&revision_id=#{draft.id}").body)
    refute activation.fetch("blocked")
    assert_equal impact.fetch("affected"), activation.fetch("affected")
    @registry.activate!(connection.id, generation: 2, revision_id: draft.id)
    settings = JSON.parse(api_get("#{path}/dependencies").body).fetch("revisions").first.fetch("settings")
    assert_equal [false, true, 3], settings.values_at("enabled", "credential_configured", "budget_usd_daily")
    refute settings.key?("credential_ref")
    assert_equal initial.id, @resolver.active!(strategy.id).last.id
    assert_equal 409, archive.call(3, "core.registry.write").status
    @registry.archive!(strategy.id, generation: 1)
    assert_equal 409, archive.call(0, "core.registry.write").status
    archived = archive.call(3, "core.registry.write")
    assert_equal 200, archived.status
    assert JSON.parse(archived.body).fetch("archived_at")
  ensure
    Core::Oidc.define_method(:access_token, access_token) if access_token
    Core::Oidc.define_singleton_method(:new, oidc_constructor) if oidc_constructor
  end

  def test_http_filters_history_and_scoped_redaction
    connection, original, _, _, _, _, strategy, selected = graph
    Core::Identity.create!(user_id: @owner.id, issuer: "https://issuer.invalid", subject: "registry-owner")
    oidc_constructor = Core::Oidc.method(:new)
    access_token = Core::Oidc.instance_method(:access_token)
    Core::Oidc.define_singleton_method(:new) { allocate }
    Core::Oidc.define_method(:access_token) do |token, scope:|
      raise Core::Oidc::Error unless token == scope

      { "iss" => "https://issuer.invalid", "sub" => "registry-owner", "iat" => Time.now.to_i }
    end

    rows = api_get("/resources?kind=connection&q=provider&state=draft")
    assert_equal [connection.id], JSON.parse(rows.body).fetch("items").pluck("id")
    history = api_get("/resources/#{connection.id}/revisions")
    assert_equal [original.id], JSON.parse(history.body).fetch("items").pluck("id")
    assert_empty JSON.parse(api_get("/resources/#{connection.id}/revisions?after=#{original.id}").body).fetch("items")
    assert_equal 422, api_get("/resources?after=-1").status

    detail = api_get("/resources/#{connection.id}/revisions/#{original.id}")
    assert_equal 200, detail.status
    assert_equal "https://provider.invalid/v1", JSON.parse(detail.body).dig("settings", "endpoint")
    refute_includes detail.body, "security:"

    path = "/resources/#{strategy.id}/snapshot"
    assert_equal 401, api_get(path).status
    snapshot = api_get(path, token: "core.registry.use")
    assert_equal 200, snapshot.status
    assert_equal "no-store", snapshot["Cache-Control"]
    assert_equal selected.id, JSON.parse(snapshot.body).fetch("revision_id")
    refute_includes snapshot.body, "credential_ref"
    refute_includes snapshot.body, "provider.invalid"
    assert_equal 401, api_get("/resources/#{strategy.id}/dependencies", token: "core.registry.use").status
    assert_equal 4, JSON.parse(api_get("/resources/#{strategy.id}/dependencies").body).fetch("revisions").length

    archive_legacy_dependency(connection)
    assert_equal 404, api_get(path, token: "core.registry.use").status
    archived = api_get("/resources?state=archived")
    assert_equal [connection.id], JSON.parse(archived.body).fetch("items").pluck("id")
    assert_equal 200, api_get("/resources/#{connection.id}/revisions").status
  ensure
    Core::Oidc.define_method(:access_token, access_token) if access_token
    Core::Oidc.define_singleton_method(:new, oidc_constructor) if oidc_constructor
  end

  def test_shared_cross_language_registry_contract_cases
    fixture_path = Rails.root.join("test/core/fixtures/registry_contract_cases.json")
    cases = JSON.parse(fixture_path.read).fetch("cases")
    prev = ENV["CORE_ALLOW_LOOPBACK_HTTP"]
    cases.each do |c|
      ENV["CORE_ALLOW_LOOPBACK_HTTP"] = c["allow_loopback_http"] ? "1" : "0"
      if c.fetch("valid")
        validated = Core::RegistryConfig.validate!(c.fetch("kind"), c.fetch("settings"))
        assert_equal c.fetch("settings"), validated, "expected valid case #{c['name']}"
      else
        assert_raises(Core::Registry::Invalid, "expected invalid case #{c['name']}") do
          Core::RegistryConfig.validate!(c.fetch("kind"), c.fetch("settings"))
        end
      end
    end
  ensure
    prev.nil? ? ENV.delete("CORE_ALLOW_LOOPBACK_HTTP") : ENV["CORE_ALLOW_LOOPBACK_HTTP"] = prev
  end

  def test_tls_ref_ownership_and_idempotent_activation_and_counts
    conn_a, rev_a = @registry.create!(name: "ConnA", kind: "connection", settings: connection_settings("a"))
    ref_a = rev_a.settings.fetch("credential_ref")

    # Cannot bind ConnA's credential_ref into ConnB's tls_ca_ref.
    assert_raises(Core::Registry::Invalid) do
      @registry.create!(name: "ConnB", kind: "connection",
        settings: connection_settings("b").merge("tls_ca_ref" => ref_a))
    end
    conn_b, _ = @registry.create!(name: "ConnB", kind: "connection", settings: connection_settings("b"))
    assert_raises(Core::Registry::Invalid) do
      @registry.revise!(conn_b.id, generation: 0,
        settings: connection_settings("b").merge("tls_ca_ref" => ref_a))
    end

    # Activation is idempotent: repeat activation does NOT bump generation or emit duplicate audit rows.
    res1, changed1 = @registry.activate_with_status!(conn_a.id, generation: 0, revision_id: rev_a.id)
    assert_equal true, changed1
    assert_equal 1, res1.generation
    audits_after_first = Core::AuditEvent.where(resource_id: conn_a.id, action: "activate").count
    res2, changed2 = @registry.activate_with_status!(conn_a.id, generation: 1, revision_id: rev_a.id)
    assert_equal false, changed2
    assert_equal 1, res2.generation
    assert_equal audits_after_first, Core::AuditEvent.where(resource_id: conn_a.id, action: "activate").count
    # Stale generation remains fenced even when targeting the already-active revision.
    assert_raises(Core::Registry::Stale) do
      @registry.activate_with_status!(conn_a.id, generation: 0, revision_id: rev_a.id)
    end

    # effective_permissions_for atomically includes kind, archived, owner_id, and credential_ref.
    eff = @registry.effective_permissions_for(conn_a.id)
    assert_equal "connection", eff[:kind]
    assert_equal false, eff[:archived]
    assert_equal ref_a, eff[:credential_ref]
  end

  def test_search_profile_contract_and_personal_search_default
    _, conn = @registry.create!(name: "OpenRouter", kind: "connection", settings: connection_settings.merge(
      "provider" => "openrouter", "capabilities" => %w[embeddings rerank]
    ))
    _, embed_model = @registry.create!(name: "Embed", kind: "model", dependency_id: conn.id, settings: {
      "model_code" => "google/gemini-embedding-2", "capabilities" => ["embeddings"], "modalities" => ["text"]
    })
    _, rerank_model = @registry.create!(name: "Rerank", kind: "model", dependency_id: conn.id, settings: {
      "model_code" => "nvidia/nemotron-3.5-rerank-8b:free", "capabilities" => ["rerank"], "modalities" => ["text"]
    })
    # Search profile with rerank enabled requires a rerank binding.
    assert_raises(Core::Registry::Invalid) do
      @registry.create!(name: "Bad Search", kind: "profile", settings: {
        "workflow_contract" => "search", "workflow_version" => 1,
        "search_config" => { "rerank" => { "enabled" => true, "candidate_limit" => 20, "return_limit" => 5, "failure_policy" => "required" } }
      }, bindings: [{ "model_revision_id" => embed_model.id, "role" => "query_embedding", "priority" => 0 }])
    end

    search_profile, search_rev = @registry.create!(name: "My Search Profile", kind: "profile", settings: {
      "workflow_contract" => "search", "workflow_version" => 1,
      "search_config" => {
        "target_representation" => "embedding",
        "query_modalities" => ["text"],
        "default_top_k" => 20,
        "rerank" => { "enabled" => true, "candidate_limit" => 50, "return_limit" => 10, "failure_policy" => "required" }
      }
    }, bindings: [
      { "model_revision_id" => embed_model.id, "role" => "query_embedding", "priority" => 0 },
      { "model_revision_id" => rerank_model.id, "role" => "rerank", "priority" => 0 }
    ])
    @registry.activate!(search_profile.id, generation: 0, revision_id: search_rev.id)

    # Personal Search Profile default is independent of Analysis Profile default and enforces workflow_contract.
    analysis_prefs = Core::AnalysisPreferences.new(@owner)
    search_prefs = Core::SearchPreferences.new(@owner)
    assert_raises(Core::Registry::Invalid) do
      analysis_prefs.update!(generation: 0, resource_id: search_profile.id, revision_id: search_rev.id)
    end
    saved = search_prefs.update!(generation: 0, resource_id: search_profile.id, revision_id: search_rev.id)
    assert_equal({ generation: 1, state: "ready", profile: { resource_id: search_profile.id, revision_id: search_rev.id, name: "My Search Profile" } }, saved)
    assert_equal "unset", analysis_prefs.read.fetch(:state)
  end

  def test_ollama_native_default_capabilities_cannot_bypass_rerank_or_image_embed
    _, ollama_conn = @registry.create!(name: "OllamaNoCaps", kind: "connection", settings: connection_settings.merge(
      "endpoint" => "https://ollama.invalid", "provider" => "ollama", "dialect" => "ollama_native"
    ))
    assert_raises(Core::Registry::Invalid) do
      @registry.create!(name: "OllamaRerank", kind: "model", dependency_id: ollama_conn.id,
        settings: { "model_code" => "rerank:latest", "capabilities" => ["rerank"] })
    end
    assert_raises(Core::Registry::Invalid) do
      @registry.create!(name: "OllamaImageEmbed", kind: "model", dependency_id: ollama_conn.id,
        settings: { "model_code" => "llava:latest", "capabilities" => ["embeddings"], "modalities" => ["image"] })
    end
  end

  private

  # Pre-guard installations may already contain an archived dependency.
  def archive_legacy_dependency(resource)
    resource.update!(generation: resource.reload.generation + 1, archived_at: Time.current)
  end

  def competing_write(first, contender)
    ready = Queue.new
    writer = nil
    @db.transaction do
      first.call
      writer = Thread.new do
        Core::Resource.with_connection do |connection|
          ready << connection.select_value("SELECT pg_backend_pid()")
          contender.call
        end
      rescue Core::Registry::InUse, ActiveRecord::RecordNotFound => error
        error.class
      end
      pid = ready.pop(timeout: 5)
      assert pid, "competing transaction did not start"
      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 5
      Core::Resource.uncached do
        until @db.select_value("SELECT pg_backend_pid() = ANY(pg_blocking_pids(#{pid}))")
          flunk "competing transaction did not wait for the resource" if !writer.alive? ||
            Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
          Thread.pass
        end
      end
    end
    writer.value
  ensure
    writer&.join
  end

  def graph
    connection, initial = @registry.create!(name: "Provider", kind: "connection", settings: connection_settings)
    model, model_revision = @registry.create!(name: "Model", kind: "model",
      settings: { "model_code" => "synthetic", "context_window" => 128, "max_output_tokens" => 64 },
      dependency_id: initial.id)
    profile, profile_revision = @registry.create!(name: "Profile", kind: "profile",
      settings: { "overrides" => { "temperature" => 0.3, "max_output_tokens" => 32 } },
      bindings: [{ "model_revision_id" => model_revision.id, "role" => "primary", "priority" => 0 }])
    strategy, strategy_revision = @registry.create!(name: "Strategy", kind: "strategy",
      settings: { "semantics_version" => 1, "timeout_seconds" => 30, "max_attempts" => 2 }, dependency_id: profile_revision.id)
    @registry.activate!(strategy.id, generation: 0, revision_id: strategy_revision.id)
    [connection, initial, model, model_revision, profile, profile_revision, strategy, strategy_revision]
  end

  def connection_settings(suffix = "original")
    { "endpoint" => "https://provider.invalid/v1", "credential_ref" => "security:registry_#{suffix}",
      "protocol" => "https-json", "connect_timeout_seconds" => 8 }
  end

  def seed_user(name)
    user = User.insert_all!([{ name: name, name_normalized: name, password_hash: "synthetic-disabled",
      level: User.get_user_level(:member) }], returning: [:id]).rows.first.first
    Core::Account.create!(user_id: user, state: "active")
    User.find(user)
  end

  def grant(resource, permission)
    @registry.change_grant!(resource.id, generation: resource.reload.generation, permission: permission, user_id: @reader.id)
  end

  def assert_db_rejected
    assert_raises(ActiveRecord::StatementInvalid) do
      @db.transaction(requires_new: true) { yield }
    end
  end

  def api_get(path, token: "core.registry.read")
    Rack::MockRequest.new(Rails.application).get("https://core.invalid/core/v1#{path}",
      "HTTP_AUTHORIZATION" => "Bearer #{token}", "REMOTE_ADDR" => "192.0.2.10")
  end
end
