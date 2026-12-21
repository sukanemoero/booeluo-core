module Core
  class Registry
    class Invalid < StandardError; end
    class Stale < StandardError; end

    def initialize(actor)
      @actor = actor
    end

    def create!(name:, kind:, settings:, dependency_id: nil, bindings: [])
      invalid! unless Resource::KINDS.include?(kind) && name.is_a?(String) &&
        name.strip == name && name.length.between?(1, 120) && !name.match?(/[[:cntrl:]]/)

      Resource.transaction do
        lock_actor!
        resource = Resource.create!(owner_id: @actor.id, name: name, kind: kind)
        revision = append!(resource, settings, dependency_id, bindings)
        audit!(resource, "create")
        [resource, revision]
      end
    end

    def revise!(id, generation:, settings:, dependency_id: nil, bindings: [])
      change!(id, "edit", generation) do |resource|
        revision = append!(resource, settings, dependency_id, bindings)
        resource.update!(generation: resource.generation + 1)
        audit!(resource, "revise")
        [resource, revision]
      end
    end

    def activate!(id, generation:, revision_id:)
      change!(id, "edit", generation) do |resource|
        invalid! unless positive_id?(revision_id)

        revision = Revision.find_by!(resource_id: resource.id, id: revision_id)
        authorize_use!(revision)
        resource.update!(active_revision_id: revision.id, generation: resource.generation + 1)
        audit!(resource, "activate")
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
        Resource.permitted(@actor, permission).find(resource.id)
        attrs = { resource_id: resource.id, permission: permission, user_id: user_id, group_id: group_id }
        revoke ? Grant.where(attrs).delete_all : Grant.find_or_create_by!(attrs)
        resource.update!(generation: resource.generation + 1)
        audit!(resource, revoke ? "revoke" : "grant")
      end
    end

    def authorize_use!(revision)
      permitted = Resource.permitted(@actor, "use")
      queue = [revision]
      checked = Set.new
      until queue.empty?
        dependency = queue.pop
        next unless checked.add?(dependency.id)

        permitted.find(dependency.resource_id)
        queue.concat(dependency.dependencies)
      end
      revision
    end

    private

    def lock_actor!
      raise ActiveRecord::RecordNotFound unless @actor && !@actor.is_anonymous? && @actor.is_member_or_higher?

      Account.lock.find_by!(user_id: @actor.id, state: "active")
    end

    def change!(id, permission, generation)
      invalid! unless generation.is_a?(Integer) && generation >= 0

      Resource.transaction do
        lock_actor!
        resource = Resource.permitted(@actor, permission).lock.find(id)
        raise Stale unless resource.generation == generation

        yield resource
      end
    end

    def append!(resource, settings, dependency_id, bindings)
      settings = validated_settings(resource.kind, settings)
      invalid! unless bindings.is_a?(Array)

      if resource.kind == "profile"
        invalid! unless dependency_id.nil? && bindings.length.between?(1, 16)

        id = Revision.connection.select_value("SELECT nextval(pg_get_serial_sequence('core_revisions', 'id'))")
        bindings.each do |binding|
          invalid! unless binding.is_a?(Hash) && binding.keys.sort == %w[model_revision_id priority role] &&
            binding["role"].is_a?(String) && binding["role"].match?(/\A[a-z][a-z0-9_]{0,31}\z/) &&
            binding["priority"].is_a?(Integer) && binding["priority"].between?(0, 1000)
          model = dependency!(binding["model_revision_id"], "model")
          ProfileBinding.create!(profile_revision_id: id, model_revision_id: model.id,
            role: binding["role"], priority: binding["priority"])
        end
      else
        invalid! unless bindings.empty?
        case resource.kind
        when "model" then dependency!(dependency_id, "connection")
        when "strategy" then dependency!(dependency_id, "profile")
        else invalid! unless dependency_id.nil?
        end
      end

      attributes = { resource_id: resource.id, kind: resource.kind, settings: settings,
        created_by: @actor.id, dependency_id: dependency_id }
      attributes[:id] = id if id
      Revision.create!(attributes)
    end

    def dependency!(id, kind)
      invalid! unless positive_id?(id)

      authorize_use!(Revision.find_by!(id: id, kind: kind))
    end

    def validated_settings(kind, settings)
      invalid! unless settings.is_a?(Hash)
      case kind
      when "connection"
        invalid! unless settings.keys.sort == %w[credential_ref endpoint protocol] &&
          settings["protocol"] == "https-json" && settings["endpoint"].is_a?(String) &&
          settings["endpoint"].bytesize <= 512 && settings["credential_ref"].is_a?(String) &&
          settings["credential_ref"].match?(/\Asecurity:[a-zA-Z0-9_-]{1,96}\z/)
        HttpsJson.url(settings["endpoint"])
      when "model"
        invalid! unless settings.keys == ["model_code"] && settings["model_code"].is_a?(String) &&
          settings["model_code"].match?(/\A[a-zA-Z0-9_.\/-]{1,120}\z/)
      when "profile"
        invalid! unless settings.empty?
      when "strategy"
        invalid! unless settings.keys.sort == %w[semantics_version timeout_seconds] &&
          settings["semantics_version"] == 1 && settings["timeout_seconds"].is_a?(Integer) &&
          settings["timeout_seconds"].between?(1, 120)
      end
      settings
    rescue HttpsJson::Error
      invalid!
    end

    def positive_id?(value)
      value.is_a?(Integer) && value.between?(1, 2**63 - 1)
    end

    def audit!(resource, action)
      AuditEvent.create!(actor_id: @actor.id, resource_id: resource.id, action: action)
    end

    def invalid!
      raise Invalid, "invalid registry configuration"
    end
  end
end
