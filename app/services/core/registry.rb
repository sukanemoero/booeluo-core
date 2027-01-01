module Core
  class Registry
    class Invalid < StandardError; end
    class Stale < StandardError; end
    class InUse < StandardError; end

    IMPACT_PERMISSIONS = { "activate" => "edit", "archive" => "delete", "pause" => "manage", "resume" => "manage" }.freeze

    TLS_REF_KEYS = %w[tls_policy_ref tls_ca_ref tls_client_cert_ref tls_client_key_ref].freeze

    def initialize(actor, authenticated: nil)
      @actor = actor
      @authenticated = authenticated
      @snapshot = Snapshot.new(actor, authenticated: authenticated)
    end

    def create!(name:, kind:, settings:, dependency_id: nil, bindings: [], approved_credential_ref: nil)
      invalid! unless Resource::KINDS.include?(kind) && valid_name?(name)

      with_actor! do
        resource = Resource.create!(owner_id: @actor.id, name: name, kind: kind)
        if kind == "connection" && settings.is_a?(Hash) && settings["protocol"] != "http-json"
          allocated_cred = ResourceCredential.allocate_for!(
            resource,
            actor_id: @actor.id,
            approved_ref: approved_credential_ref
          )
          validate_owned_tls_refs!(settings, allocated_cred.credential_ref)
          settings = settings.merge("credential_ref" => allocated_cred.credential_ref)
        end
        revision = append!(resource, settings, dependency_id, bindings)
        audit!(resource, "create", revision.id)
        [resource, revision]
      end
    end

    def rename!(id, generation:, name:)
      invalid! unless valid_name?(name)

      change!(id, "edit", generation) do |resource|
        resource.update!(name: name, generation: resource.generation + 1)
        audit!(resource, "rename")
        resource
      end
    end

    def revise!(id, generation:, settings:, dependency_id: nil, bindings: [])
      change!(id, "edit", generation) do |resource|
        permission = permitted("edit").where(id: resource.id)
        if resource.kind == "connection" && settings.is_a?(Hash) && settings["protocol"] != "http-json"
          owned = ResourceCredential.find_by(resource_id: resource.id) ||
            ResourceCredential.allocate_for!(resource, actor_id: @actor.id)
          if settings.key?("credential_ref") && settings["credential_ref"] != owned.credential_ref
            invalid!
          end
          validate_owned_tls_refs!(settings, owned.credential_ref)
          settings = settings.merge("credential_ref" => owned.credential_ref)
        end
        revision = append!(resource, settings, dependency_id, bindings, requiring: permission)
        resource.update!(generation: resource.generation + 1)
        audit!(resource, "revise", revision.id)
        [resource, revision]
      end
    end

    def activate!(id, generation:, revision_id:)
      resource, _changed = activate_with_status!(id, generation: generation, revision_id: revision_id)
      resource
    end

    def activate_with_status!(id, generation:, revision_id:)
      change!(id, "edit", generation) do |resource|
        invalid! unless positive_id?(revision_id)

        revision = Revision.find_by!(resource_id: resource.id, id: revision_id)
        check_activation!(resource.id, revision.id, lock: true)
        if resource.active_revision_id == revision.id
          next [resource, false]
        end
        resource.update!(active_revision_id: revision.id, generation: resource.generation + 1)
        audit!(resource, "activate", revision.id)
        [resource, true]
      end
    end

    def impact(id, action:, revision_id: nil)
      permission = IMPACT_PERMISSIONS.fetch(action) { invalid! }
      invalid! unless positive_id?(id) && id <= RegistryImpact::MAX_SAFE_INTEGER
      invalid! if action == "activate" && revision_id.nil?
      viewable = permitted("view")
      target = viewable.where(id: id)
      unless revision_id.nil?
        invalid! unless positive_id?(revision_id) && revision_id <= RegistryImpact::MAX_SAFE_INTEGER
        target = target.where(id: Revision.where(id: revision_id).select(:resource_id))
      end

      result = RegistryImpact.new(target).preview!(viewable: viewable, writable: permitted(permission), action: action)
      if action == "activate" && !result[:blocked]
        begin
          check_activation!(id, revision_id, lock: false)
        rescue ActiveRecord::RecordNotFound, Invalid
          result[:blocked] = true
        end
      end
      result
    end

    def set_paused!(id, generation:, paused:)
      invalid! unless [true, false].include?(paused)
      change!(id, "manage", generation) do |resource|
        if resource.paused != paused
          resource.update!(paused: paused, generation: resource.generation + 1)
          audit!(resource, paused ? "pause" : "resume")
          AuthzOutboxEvent.emit!(paused ? "resource.paused" : "resource.resumed",
            resource_id: resource.id, generation: resource.generation)
        end
        resource
      end
    end

    def archive!(id, generation:)
      change!(id, "delete", generation) do |resource|
        # Snapshot.use!(lock: true) takes FOR SHARE on every pinned resource
        # and rechecks after waiting. Query afresh after change!'s FOR UPDATE
        # so either we see the new activation or it sees our archive.
        raise InUse if RegistryImpact.new(Resource.where(id: resource.id)).in_use?

        resource.update!(archived_at: Time.current, generation: resource.generation + 1)
        AuthzOutboxEvent.emit!("resource.archived", resource_id: resource.id, generation: resource.generation)
        audit!(resource, "archive")
        resource
      end
    end

    def change_grant!(id, generation:, permission:, user_id: nil, group_id: nil, revoke: false)
      # A delegated sharer cannot confer authority they do not themselves hold.
      change!(id, "share", generation) do |resource|
        invalid! unless Resource::PERMISSIONS.include?(permission) && (user_id.nil? != group_id.nil?) &&
          positive_id?(user_id || group_id)
        sharable = permitted("share").select(:id)
        permitted(permission).where(id: sharable).find(resource.id)
        attrs = { resource_id: resource.id, permission: permission, user_id: user_id, group_id: group_id }
        revoke ? Grant.where(attrs).delete_all : Grant.find_or_create_by!(attrs)
        resource.update!(generation: resource.generation + 1)
        AuthzOutboxEvent.emit!(
          revoke ? "grant.revoked" : "grant.granted",
          resource_id: resource.id,
          user_id: user_id,
          group_id: group_id,
          generation: resource.generation
        )
        audit!(resource, revoke ? "revoke" : "grant")
        resource
      end
    end

    def batch_change_grants!(id, generation:, ops:)
      invalid! unless ops.is_a?(Array) && ops.length.between?(1, 64)

      change!(id, "share", generation) do |resource|
        sharable = permitted("share").select(:id)
        touched_users = []
        touched_groups = []
        ops.each do |op|
          invalid! unless op.is_a?(Hash) && (op.keys - %w[action permission user_id group_id]).empty?
          action = op["action"]
          permission = op["permission"]
          uid = op["user_id"]
          gid = op["group_id"]
          invalid! unless %w[grant revoke].include?(action) &&
            Resource::PERMISSIONS.include?(permission) &&
            (uid.nil? != gid.nil?) && positive_id?(uid || gid)
          permitted(permission).where(id: sharable).find(resource.id)
          attrs = { resource_id: resource.id, permission: permission, user_id: uid, group_id: gid }
          if action == "revoke"
            Grant.where(attrs).delete_all
          else
            Grant.find_or_create_by!(attrs)
          end
          touched_users << uid if uid
          touched_groups << gid if gid
          AuthzOutboxEvent.emit!(
            action == "revoke" ? "grant.revoked" : "grant.granted",
            resource_id: resource.id,
            user_id: uid,
            group_id: gid,
            generation: resource.generation + 1
          )
        end
        resource.update!(generation: resource.generation + 1)
        audit!(resource, "grant")
        resource
      end
    end

    def permissions_for(id, after: 0, limit: 50)
      resource = permitted("manage").find(id)
      rows = Grant.where(resource_id: resource.id).where("id > ?", after).order(:id).limit(limit + 1).to_a
      page = rows.first(limit)
      user_ids = page.filter_map(&:user_id).uniq
      group_ids = page.filter_map(&:group_id).uniq
      users = User.where(id: user_ids).index_by(&:id)
      groups = Group.where(id: group_ids).index_by(&:id)
      {
        resource_id: resource.id,
        owner_id: resource.owner_id,
        owner_name: User.find_by(id: resource.owner_id)&.name,
        generation: resource.generation,
        items: page.map do |g|
          if g.user_id
            { id: g.id, principal_type: "user", principal_id: g.user_id,
              principal_name: users[g.user_id]&.name, permission: g.permission }
          else
            { id: g.id, principal_type: "group", principal_id: g.group_id,
              principal_name: groups[g.group_id]&.name, permission: g.permission }
          end
        end,
        next: (page.last.id.to_s if rows.length > limit)
      }
    end

    def effective_permissions_for(id, target_user_id: nil)
      resource = if target_user_id.nil? || target_user_id == @actor.id
        permitted("view").find(id)
      else
        permitted("manage").find(id)
      end
      subject_id = target_user_id || @actor.id
      subject_user = User.find(subject_id)
      subject_account = Account.find_by(user_id: subject_id)
      active = subject_user.is_member_or_higher? && subject_account&.state == "active"
      is_owner = resource.owner_id == subject_id
      direct_grants = Grant.where(resource_id: resource.id, user_id: subject_id).pluck(:permission)
      group_ids = Membership.where(user_id: subject_id).pluck(:group_id)
      group_rows = group_ids.empty? ? [] : Grant.where(resource_id: resource.id, group_id: group_ids).to_a
      groups_by_id = group_ids.empty? ? {} : Group.where(id: group_ids).index_by(&:id)

      provenance = {}
      effective = []
      if active
        Resource::PERMISSIONS.each do |perm|
          sources = []
          sources << "owner" if is_owner
          sources << "direct" if direct_grants.include?(perm)
          group_rows.each do |gr|
            sources << "group:#{groups_by_id[gr.group_id]&.name || gr.group_id}" if gr.permission == perm
          end
          if sources.any?
            effective << perm
            provenance[perm] = sources
          end
        end
      end

      # A placeholder per hidden pin would still disclose its kind and count.
      pins = resource.active_revision&.dependencies || []
      visible = Resource.permitted(@actor, "view", include_archived: true, authenticated: @authenticated)
        .where(id: pins.map(&:resource_id)).index_by(&:id)
      usable = Resource.permitted(subject_user, "use").where(id: visible.keys).ids.to_set
      dependencies = pins.filter_map do |pin|
        dependency = visible[pin.resource_id]
        next unless dependency

        { resource_id: dependency.id, revision_id: pin.id, kind: dependency.kind,
          name: dependency.name, archived: dependency.archived_at.present?,
          target_can_use: active && usable.include?(dependency.id), visible: true }
      end

      result = {
        resource_id: resource.id,
        kind: resource.kind,
        archived: resource.archived_at.present?,
        owner_id: resource.owner_id,
        user_id: subject_id,
        active: active,
        is_owner: is_owner,
        effective_permissions: effective,
        provenance: provenance,
        dependencies: dependencies,
        dependencies_complete: dependencies.length == pins.length
      }
      if resource.kind == "connection"
        owned = ResourceCredential.find_by(resource_id: resource.id)
        result[:credential_ref] = owned.credential_ref if owned
      end
      result
    end

    def authorize_use!(revision)
      @snapshot.use!([revision.id])
      revision
    end

    def with_actor!
      Resource.uncached do
        Resource.transaction(requires_new: true) do
          lock_actor!
          yield
        end
      end
    end

    private

    def lock_actor!
      raise ActiveRecord::RecordNotFound unless @actor && !@actor.is_anonymous?
      lock_mode = "FOR NO KEY UPDATE"
      raise ActiveRecord::RecordNotFound unless User.lock(lock_mode).find(@actor.id).is_member_or_higher?

      Account.lock(lock_mode).find_by!(user_id: @actor.id, state: "active")
      @authenticated&.find_by!(user_id: @actor.id)
    end

    def permitted(permission)
      Resource.permitted(@actor, permission, authenticated: @authenticated)
    end

    def change!(id, permission, generation)
      invalid! unless generation.is_a?(Integer) && generation.between?(0, 2**63 - 2)

      with_actor! do
        scope = permitted(permission)
        resource = scope.lock.find(id)
        scope.find(resource.id)
        raise Stale unless resource.generation == generation

        yield resource
      end
    end

    def append!(resource, settings, dependency_id, bindings, requiring: nil)
      RegistryConfig.validate!(resource.kind, settings)
      invalid! unless bindings.is_a?(Array)

      if resource.kind == "profile"
        invalid! unless dependency_id.nil?
        id = append_bindings!(settings, bindings, requiring: requiring)
      else
        invalid! unless bindings.empty?
        case resource.kind
        when "model"
          connection = dependencies!([dependency_id], "connection", requiring: requiring).first
          RegistryConfig.validate_connection_capabilities!(settings, RegistryConfig.validate!("connection", connection.settings))
        when "strategy"
          profile = dependencies!([dependency_id], "profile", requiring: requiring).first
          if settings["selection"] == "primary_only"
            invalid! unless Snapshot.bindings(profile).any? { |binding| binding.fetch("role") == "primary" }
          end
        else invalid! unless dependency_id.nil?
        end
      end

      attributes = { resource_id: resource.id, kind: resource.kind, settings: settings,
        created_by: @actor.id, dependency_id: dependency_id }
      if resource.kind == "connection" && settings["credential_version"].is_a?(Integer)
        attributes[:credential_version] = settings["credential_version"]
      end
      attributes[:id] = id if id
      Revision.create!(attributes)
    end

    def append_bindings!(settings, bindings, requiring:)
      invalid! unless bindings.length.between?(1, Snapshot::MAX_BINDINGS)

      bindings.each do |binding|
        invalid! unless binding.is_a?(Hash) && (%w[model_revision_id priority role] - binding.keys).empty? &&
           (binding.keys - %w[model_revision_id priority role required overrides]).empty? &&
           [true, false].include?(binding.fetch("required", true)) &&
          binding["role"].is_a?(String) && binding["role"].match?(/\A[a-z][a-z0-9_]{0,31}\z/) &&
          binding["priority"].is_a?(Integer) && binding["priority"].between?(0, 1000)
      end
      priorities = bindings.map { |binding| binding.values_at("role", "priority") }
      models_by_role = bindings.map { |binding| binding.values_at("role", "model_revision_id") }
      invalid! unless priorities.uniq == priorities && models_by_role.uniq == models_by_role

      graph = @snapshot.use!(bindings.pluck("model_revision_id"), lock: true, requiring: requiring)
      roots = graph.select { |node| node[:snapshot_depth].zero? }
      raise ActiveRecord::RecordNotFound unless roots.all? { |root| root.kind == "model" }
      by_id = graph.index_by(&:id)
      invalid! if bindings.none? { |binding| binding.fetch("required", true) }
      validate_profile_bindings!(settings, bindings, by_id)
      id = Revision.with_connection do |connection|
        connection.select_value("SELECT nextval(pg_get_serial_sequence('core_revisions', 'id'))")
      end
      bindings.each do |binding|
        ProfileBinding.create!(binding.merge("profile_revision_id" => id))
      end
      id
    end

    def validate_profile_bindings!(settings, bindings, by_id)
      contract = settings["workflow_contract"]
      roles = bindings.map { |b| b.fetch("role") }
      if contract == "search"
        invalid! unless (roles - RegistryConfig::SEARCH_ROLES).empty?
        if settings.dig("search_config", "rerank", "enabled") == true
          invalid! unless roles.include?("rerank")
        end
      elsif contract == "analysis"
        invalid! unless (roles - RegistryConfig::ANALYSIS_ROLES).empty?
      end

      bindings.each do |binding|
        model = by_id.fetch(binding.fetch("model_revision_id"))
        conn = model.dependency_id ? by_id[model.dependency_id] : nil
        model_settings = RegistryConfig.validate!("model", model.settings)
        conn_settings = conn ? RegistryConfig.validate!("connection", conn.settings) : nil
        overrides = binding.fetch("overrides", {})
        RegistryConfig.validate_binding_overrides!(overrides,
          model_settings: model_settings, connection_settings: conn_settings)
        effective = settings.fetch("overrides", {}).merge(overrides.slice("temperature", "top_p", "max_output_tokens"))
        RegistryConfig.validate_overrides!({ "overrides" => effective }, [model])

        role = binding.fetch("role")
        caps = Array(model_settings["capabilities"])
        mods = Array(model_settings["modalities"])
        if contract == "search"
          if role == "rerank"
            invalid! unless caps.include?("rerank")
          else
            invalid! unless caps.include?("embeddings")
            req_mods = Array(settings.dig("search_config", "query_modalities"))
            if role == "query_embedding" && req_mods.any? && mods.any?
              invalid! unless (req_mods - mods).empty?
            end
          end
        elsif contract == "analysis"
          if %w[embedding semantic affective subject region_embedding enriched].include?(role) && caps.any?
            invalid! unless caps.include?("embeddings")
          elsif role == "vision" && caps.any?
            invalid! unless (caps & %w[vision chat]).any?
          elsif role == "content_rating" && caps.any?
            invalid! unless (caps & %w[content_rating vision chat]).any?
          elsif role == "region_detect" && caps.any?
            invalid! unless (caps & %w[regions vision chat]).any?
          elsif role == "compare" && caps.any?
            invalid! unless (caps & %w[vision chat]).any?
          end
        end
      end
    end

    def check_activation!(id, revision_id, lock:)
      graph = @snapshot.use!([revision_id], lock: lock, requiring: permitted("edit").where(id: id))
      validate_graph_policy!(graph)
    end

    def validate_graph_policy!(graph)
      by_id = graph.index_by(&:id)
      connection_ids = graph.filter_map do |node|
        node.resource_id if node.kind == "connection" && node.settings["protocol"] != "http-json"
      end
      credentials = ResourceCredential.where(resource_id: connection_ids).index_by(&:resource_id)
      graph.each do |node|
        validated = RegistryConfig.validate!(node.kind, node.settings)
        case node.kind
        when "connection"
          if validated["protocol"] != "http-json"
            owned = credentials[node.resource_id]
            if owned
              invalid! if validated["credential_ref"] != owned.credential_ref
              validate_owned_tls_refs!(validated, owned.credential_ref)
            end
          end
        when "model"
          conn = by_id.fetch(node.dependency_id)
          RegistryConfig.validate_connection_capabilities!(validated, RegistryConfig.validate!("connection", conn.settings))
        when "profile"
          validate_profile_bindings!(validated, Snapshot.bindings(node), by_id)
        end
      end
    end

    def validate_owned_tls_refs!(settings, owned_ref)
      TLS_REF_KEYS.each do |key|
        next unless settings.key?(key)
        invalid! unless settings[key] == owned_ref
      end
    end

    def dependencies!(ids, kind, requiring:)
      invalid! unless ids.all? { |id| positive_id?(id) }

      roots = @snapshot.use!(ids, lock: true, requiring: requiring).select { |node| node[:snapshot_depth].zero? }
      raise ActiveRecord::RecordNotFound unless roots.all? { |root| root.kind == kind }

      roots
    end

    def valid_name?(name)
      name.is_a?(String) && name.strip == name && name.length.between?(1, 120) && !name.match?(/[[:cntrl:]]/)
    end

    def positive_id?(value)
      value.is_a?(Integer) && value.between?(1, 2**63 - 1)
    end

    def audit!(resource, action, revision_id = nil)
      AuditEvent.create!(actor_id: @actor.id, resource_id: resource.id,
        action: action, generation: resource.generation, revision_id: revision_id)
    end

    def invalid!
      raise Invalid, "invalid registry configuration"
    end
  end
end
