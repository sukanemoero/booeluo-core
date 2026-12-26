module Core
  class Registry
    class Invalid < StandardError; end
    class Stale < StandardError; end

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
          settings = settings.merge("credential_ref" => owned.credential_ref)
        end
        revision = append!(resource, settings, dependency_id, bindings, requiring: permission)
        resource.update!(generation: resource.generation + 1)
        audit!(resource, "revise", revision.id)
        [resource, revision]
      end
    end

    def activate!(id, generation:, revision_id:)
      change!(id, "edit", generation) do |resource|
        invalid! unless positive_id?(revision_id)

        revision = Revision.find_by!(resource_id: resource.id, id: revision_id)
        permission = permitted("edit").where(id: resource.id)
        @snapshot.use!([revision.id], lock: true, requiring: permission)
        resource.update!(active_revision_id: revision.id, generation: resource.generation + 1)
        audit!(resource, "activate", revision.id)
        resource
      end
    end

    # Run only by an operator after fresh Security verification until an online
    # step-up adapter is agreed. There is no web route for ACL or archive writes.
    def archive!(id, generation:)
      change!(id, "delete", generation) do |resource|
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

      dependencies = []
      if resource.active_revision_id
        rev = Revision.find_by(id: resource.active_revision_id)
        dep_rev_ids = []
        dep_rev_ids << rev.dependency_id if rev&.dependency_id
        if rev&.kind == "profile"
          dep_rev_ids.concat(ProfileBinding.where(profile_revision_id: rev.id).pluck(:model_revision_id))
        end
        dep_rev_ids.uniq.each do |dep_rev_id|
          dep_rev = Revision.find_by(id: dep_rev_id)
          next unless dep_rev

          dep_res = Resource.find_by(id: dep_rev.resource_id)
          next unless dep_res

          can_see = Resource.permitted(@actor, "view", include_archived: true, authenticated: @authenticated).exists?(id: dep_res.id)
          target_can_use = active && Resource.permitted(subject_user, "use").exists?(id: dep_res.id)
          if can_see
            dependencies << {
              resource_id: dep_res.id, revision_id: dep_rev.id, kind: dep_res.kind,
              name: dep_res.name, archived: dep_res.archived_at.present?,
              target_can_use: target_can_use, visible: true
            }
          else
            dependencies << {
              resource_id: nil, revision_id: nil, kind: dep_res.kind,
              name: nil, archived: false, target_can_use: target_can_use, visible: false
            }
          end
        end
      end

      {
        resource_id: resource.id,
        user_id: subject_id,
        active: active,
        is_owner: is_owner,
        effective_permissions: effective,
        provenance: provenance,
        dependencies: dependencies
      }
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

      models = dependencies!(bindings.pluck("model_revision_id"), "model", requiring: requiring)
      by_id = models.index_by(&:id)
      invalid! if bindings.none? { |binding| binding.fetch("required", true) }
      bindings.each do |binding|
        overrides = binding.fetch("overrides", {})
        RegistryConfig.validate_parameters!(overrides)
        effective = settings.fetch("overrides", {}).merge(overrides)
        RegistryConfig.validate_overrides!({ "overrides" => effective }, [by_id.fetch(binding.fetch("model_revision_id"))])
      end
      id = Revision.with_connection do |connection|
        connection.select_value("SELECT nextval(pg_get_serial_sequence('core_revisions', 'id'))")
      end
      bindings.each do |binding|
        ProfileBinding.create!(binding.merge("profile_revision_id" => id))
      end
      id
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
