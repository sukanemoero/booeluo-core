module Core
  class RegistryImpact
    MAX_AFFECTED = 500
    MAX_SAFE_INTEGER = 2**53 - 1

    def initialize(target)
      @target = target
    end

    # Called after the exclusive resource lock. A preview's visibility and
    # response size limits must never narrow the archive guard.
    def in_use?
      Resource.with_connection do |db|
        db.select_value(<<~SQL) != false
          #{live_paths}
          SELECT EXISTS (SELECT 1 FROM live) FROM target
        SQL
      end
    end

    def preview!(viewable:, writable:, action:)
      # Only disclose a pin if a complete path from it to a live selection
      # is visible. A hidden intermediate must not reveal a transitive link.
      rows = Resource.with_connection do |db|
        db.select_all(<<~SQL)
          #{live_paths},
          checked AS (
            SELECT pins, NOT EXISTS (
              SELECT 1 FROM core_revisions node
              WHERE node.id = ANY(live.pins)
                AND (node.resource_id NOT IN (#{viewable.select(:id).to_sql})
                  OR node.resource_id NOT BETWEEN 1 AND #{MAX_SAFE_INTEGER}
                  OR node.id NOT BETWEEN 1 AND #{MAX_SAFE_INTEGER})
            ) AS visible
            FROM live
          ),
          affected AS (
            SELECT DISTINCT ON (r.id) r.id AS resource_id, rev.id AS revision_id, r.kind, r.name, pin.depth
            FROM checked
            CROSS JOIN LATERAL unnest(checked.pins) WITH ORDINALITY pin(id, depth)
            JOIN core_revisions rev ON rev.id = pin.id
            JOIN core_resources r ON r.id = rev.resource_id
            WHERE checked.visible
            ORDER BY r.id, pin.depth, (r.active_revision_id = rev.id) DESC, rev.id DESC
          )
          SELECT target.id, target.generation, target.id IN (#{writable.select(:id).to_sql}) AS writable,
            NOT EXISTS (SELECT 1 FROM checked WHERE NOT visible) AS complete, affected.*
          FROM target LEFT JOIN affected ON true
          ORDER BY affected.depth, affected.resource_id
          LIMIT #{MAX_AFFECTED + 1}
        SQL
      end
      root = rows.first
      raise ActiveRecord::RecordNotFound unless root
      raise Registry::Invalid if root["generation"] > MAX_SAFE_INTEGER

      complete = root["complete"] && rows.length <= MAX_AFFECTED
      affected = rows.first(MAX_AFFECTED).filter_map do |row|
        next unless row["resource_id"]

        { resource_id: row["resource_id"], revision_id: row["revision_id"],
          kind: row["kind"], name: row["name"], depth: row["depth"] }
      end
      blocked = !root["writable"] || (action == "archive" && (!complete || affected.any?))
      { resource_id: root["id"], generation: root["generation"], complete: complete, blocked: blocked, affected: affected }
    end

    private

    # Follow exact revision edges (including optional roles), not resource
    # identities. Only paths ending at an active, non-archived selection are
    # live. Intermediate pins may be older than the current active revision,
    # or have no active revision of their own. Pausing releases no pins.
    def live_paths
      <<~SQL
        WITH RECURSIVE target AS (#{@target.select(:id, :generation).to_sql}),
        paths(id, pins) AS (
          SELECT rev.id, ARRAY[]::bigint[] FROM core_revisions rev JOIN target ON target.id = rev.resource_id
          UNION
          SELECT edge.id, paths.pins || edge.id
          FROM paths
          CROSS JOIN LATERAL (
            SELECT id FROM core_revisions WHERE dependency_id = paths.id
            UNION ALL
            SELECT profile_revision_id FROM core_profile_bindings WHERE model_revision_id = paths.id
          ) edge
          WHERE cardinality(paths.pins) < #{Snapshot::MAX_DEPTH}
        ),
        live AS (
          SELECT paths.pins FROM paths
          JOIN core_revisions rev ON rev.id = paths.id
          JOIN core_resources r ON r.id = rev.resource_id AND r.active_revision_id = paths.id
          WHERE r.archived_at IS NULL AND cardinality(paths.pins) > 0
        )
      SQL
    end
  end
end
