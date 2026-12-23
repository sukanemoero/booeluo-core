module Core
  class Registry
    class Invalid < StandardError; end
    class Stale < StandardError; end

    def initialize(actor, authenticated: nil)
      @actor = actor
      @authenticated = authenticated
      @snapshot = Snapshot.new(actor, authenticated: authenticated)
    end

    def create!(name:, kind:, settings:, dependency_id: nil, bindings: [])
      invalid! unless Resource::KINDS.include?(kind) && name.is_a?(String) &&
        name.strip == name && name.length.between?(1, 120) && !name.match?(/[[:cntrl:]]/)

      with_actor! do
        resource = Resource.create!(owner_id: @actor.id, name: name, kind: kind)
        revision = append!(resource, settings, dependency_id, bindings)
        audit!(resource, "create", revision.id)
        [resource, revision]
      end
    end

    def revise!(id, generation:, settings:, dependency_id: nil, bindings: [])
      change!(id, "edit", generation) do |resource|
        permission = permitted("edit").where(id: resource.id)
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
        audit!(resource, "archive")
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
        audit!(resource, revoke ? "revoke" : "grant")
      end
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
