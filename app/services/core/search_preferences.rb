module Core
  # Personal Search Profile default owned by Core. Independent of personal
  # Analysis Profile default; never confers execution consent or grants.
  class SearchPreferences
    MAX_GENERATION = 2**53 - 1
    MAX_ID = 2**63 - 1

    def initialize(actor, authenticated: nil)
      @actor = actor
      @authenticated = authenticated
    end

    def read
      account = active_accounts.find(@actor.id)
      preference = SearchPreference.find_by(user_id: account.user_id)
      return { generation: 0, state: "unset", profile: nil } unless preference
      payload(preference)
    end

    def update!(generation:, resource_id:, revision_id:)
      raise Registry::Invalid unless generation.is_a?(Integer) && generation.between?(0, MAX_GENERATION)
      clearing = resource_id.nil? && revision_id.nil?
      unless clearing || [resource_id, revision_id].all? { |id| id.is_a?(Integer) && id.between?(1, MAX_ID) }
        raise Registry::Invalid
      end

      SearchPreference.transaction do
        account = active_accounts.lock.find(@actor.id)
        pref = SearchPreference.find_or_initialize_by(user_id: account.user_id)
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
      raise Registry::Invalid unless root.settings["workflow_contract"] == "search"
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
      result.merge(state: "unavailable")
    end
  end
end
