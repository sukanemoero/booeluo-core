module Core
  # A personal default is an explicit, versioned UI preference. It never
  # authorizes dispatch, changes active revisions, or selects a fallback.
  class AnalysisPreferences
    MAX_GENERATION = 2**53 - 1
    MAX_ID = 2**63 - 1

    def initialize(actor, authenticated: nil)
      @actor = actor
      @authenticated = authenticated
    end

    def read
      account = active_accounts.find(@actor.id)
      preference = AnalysisPreference.find_by(user_id: account.user_id)
      return { generation: 0, state: "unset", profile: nil } unless preference
      payload(preference)
    end

    def update!(generation:, resource_id:, revision_id:)
      raise Registry::Invalid unless generation.is_a?(Integer) && generation.between?(0, MAX_GENERATION)
      clearing = resource_id.nil? && revision_id.nil?
      unless clearing || [resource_id, revision_id].all? { |id| id.is_a?(Integer) && id.between?(1, MAX_ID) }
        raise Registry::Invalid
      end

      AnalysisPreference.transaction do
        # Serialize first save and subsequent edits, including across
        # different browser sessions. A cleared row retains its generation.
        account = active_accounts.lock.find(@actor.id)
        pref = AnalysisPreference.find_or_initialize_by(user_id: account.user_id)
        current = pref.persisted? ? pref.generation : 0
        raise Registry::Stale unless current == generation
        root = nil
        unless clearing
          root = resolve_profile!(resource_id, lock: true)
          raise Registry::Stale unless root.id == revision_id
        end
        if pref.resource_id == resource_id && pref.revision_id == revision_id
          next root ? ready(current, root) : { generation: current, state: "unset", profile: nil }
        end
        raise Registry::Stale if current == MAX_GENERATION
        pref.update!(generation: current + 1, resource_id: resource_id,
          revision_id: revision_id, updated_at: Time.current)
        root ? ready(pref.generation, root) : { generation: pref.generation, state: "unset", profile: nil }
      end
    end

    private

    def active_accounts
      raise ActiveRecord::RecordNotFound unless @actor && @actor.is_member_or_higher?
      rows = Account.active
      @authenticated ? rows.where(user_id: @authenticated.select(:user_id)) : rows
    end

    def resolve_profile!(resource_id, lock: false)
      root = Snapshot.new(@actor, authenticated: @authenticated).active!(resource_id, lock: lock).first
      raise ActiveRecord::RecordNotFound unless root.kind == "profile" &&
        Resource.permitted(@actor, "view", authenticated: @authenticated).exists?(id: resource_id)
      contract = root.settings["workflow_contract"]
      raise Registry::Invalid unless contract.nil? || contract == "analysis"
      root
    end

    def ready(generation, root)
      { generation: generation, state: "ready", profile: {
        resource_id: root.resource_id, revision_id: root.id, name: root[:snapshot_name]
      } }
    end

    def payload(pref)
      result = { generation: pref.generation, state: "unset", profile: nil }
      return result if pref.resource_id.nil?
      root = resolve_profile!(pref.resource_id)
      return result.merge(state: "stale") unless root.id == pref.revision_id
      ready(pref.generation, root)
    rescue ActiveRecord::RecordNotFound, Registry::Invalid
      # Do not disclose IDs, names, or dependency errors after loss of ACL.
      result.merge(state: "unavailable")
    end
  end
end
