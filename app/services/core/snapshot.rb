module Core
  class Snapshot
    MAX_BINDINGS = 16
    MAX_DEPTH = 3
    MAX_REVISIONS = 2 + MAX_BINDINGS * 2

    def initialize(actor, authenticated: nil)
      @actor = actor
      @authenticated = authenticated
    end

    def active!(resource_id, permission: "use", lock: false)
      active = Resource.where(id: resource_id).select(:active_revision_id)
      roots = Revision.where(id: active)
      graph = graph!(roots, permission: permission)
      return graph unless lock

      resource_ids = graph.map(&:resource_id)
      Resource.where(id: resource_ids).order(:id).lock("FOR SHARE").pluck(:id)
      Revision.uncached { graph!(roots, permission: permission) }
    end

    def revision!(resource_id, revision_id)
      graph!(Revision.where(id: revision_id, resource_id: resource_id), permission: "view")
    end

    def use!(ids, lock: false, requiring: nil)
      roots = Revision.where(id: ids)
      graph = graph!(roots, permission: "use", root_count: ids.uniq.length, requiring: requiring)
      return graph unless lock

      # Archive/ACL changes take an exclusive resource lock. Check again after
      # waiting so permission and archive state come from one database snapshot.
      resource_ids = graph.map(&:resource_id)
      Resource.where(id: resource_ids).order(:id).lock("FOR SHARE").pluck(:id)
      Revision.uncached { graph!(roots, permission: "use", root_count: ids.uniq.length, requiring: requiring) }
    end

    def self.payload(graph, endpoint:)
      root = graph.first
      immutable(resource_id: root.resource_id, revision_id: root.id, kind: root.kind,
        revisions: graph.map { |revision| revision_payload(revision, endpoint: endpoint) })
    end

    def self.revision_payload(revision, endpoint:)
      immutable(id: revision.id, resource_id: revision.resource_id, kind: revision.kind,
        created_at: revision.created_at,
        settings: RegistryConfig.public_settings(revision.kind, revision.settings, endpoint: endpoint),
        dependency_id: revision.dependency_id, bindings: bindings(revision))
    end

    def self.bindings(revision)
      JSON.parse(revision[:snapshot_bindings]).map do |binding|
        binding.delete("required") if binding["required"] == true
        binding.delete("overrides") if binding["overrides"] == {}
        binding
      end
    end

    def self.immutable(value)
      case value
      when Hash then value.each_value { |item| immutable(item) }
      when Array then value.each { |item| immutable(item) }
      end
      value.freeze
    end
    private_class_method :immutable

    private

    def graph!(roots, permission:, root_count: 1, requiring: nil)
      permitted = Resource.permitted(@actor, permission, include_archived: true,
        authenticated: @authenticated).select(:id)
      extra_permission = requiring ? "AND EXISTS (#{requiring.select(:id).to_sql})" : ""
      nodes = Revision.find_by_sql(<<~SQL)
        WITH RECURSIVE graph(id, depth) AS (
          SELECT id, 0 FROM (#{roots.select(:id).to_sql}) roots
          UNION
          SELECT edge.id, graph.depth + 1
          FROM graph
          JOIN core_revisions parent ON parent.id = graph.id
          CROSS JOIN LATERAL (
            SELECT parent.dependency_id AS id WHERE parent.dependency_id IS NOT NULL
            UNION ALL
            SELECT model_revision_id FROM (#{profile_bindings("parent")}) profile_models
          ) edge
          WHERE graph.depth < #{MAX_DEPTH}
        )
        SELECT revision.*, graph.depth AS snapshot_depth, resource.name AS snapshot_name,
          (resource.id IN (#{permitted.to_sql}) #{extra_permission}) AS snapshot_permitted,
          COALESCE((
            SELECT jsonb_agg(to_jsonb(binding) ORDER BY role, priority)
            FROM (#{profile_bindings("revision")}) binding
          ), '[]'::jsonb)::text AS snapshot_bindings
        FROM graph
        JOIN core_revisions revision ON revision.id = graph.id
        JOIN core_resources resource ON resource.id = revision.resource_id
        ORDER BY graph.depth, graph.id
        LIMIT #{MAX_REVISIONS + 1}
      SQL

      raise ActiveRecord::RecordNotFound unless nodes.count { |node| node[:snapshot_depth].zero? } == root_count &&
        nodes.all? { |node| node[:snapshot_permitted] }

      unless nodes.length <= MAX_REVISIONS && nodes.all? { |node| complete?(node, nodes) }
        raise Registry::Invalid, "invalid registry dependency graph"
      end

      nodes
    end

    def profile_bindings(parent)
      <<~SQL
        SELECT model_revision_id, role, priority, required, overrides
        FROM core_profile_bindings
        WHERE profile_revision_id = #{parent}.id AND #{parent}.kind = 'profile'
        ORDER BY role, priority
        LIMIT #{MAX_BINDINGS + 1}
      SQL
    end

    def complete?(node, nodes)
      return nodes.any? { |dependency| dependency.id == node.dependency_id } if node.dependency_id
      return true unless node.kind == "profile"

      bindings = self.class.bindings(node)
      bindings.length.between?(1, MAX_BINDINGS) &&
        bindings.all? { |binding| nodes.any? { |model| model.id == binding.fetch("model_revision_id") } }
    end
  end
end
