class AddCoreCredentialOwnership < ActiveRecord::Migration[8.1]
  def up
    execute <<~SQL
      CREATE TABLE IF NOT EXISTS core_resource_credentials (
        resource_id bigint PRIMARY KEY REFERENCES core_resources(id),
        credential_ref text NOT NULL UNIQUE CHECK (credential_ref ~ '^security:[a-zA-Z0-9_-]{1,96}$'),
        allocated_by integer NOT NULL REFERENCES core_accounts(user_id),
        allocated_at timestamptz NOT NULL DEFAULT now()
      );

      CREATE TRIGGER core_resource_credentials_immutable
        BEFORE UPDATE OR DELETE ON core_resource_credentials
        FOR EACH ROW EXECUTE FUNCTION core_immutable_record();

      -- Backfill unambiguously owned legacy connection credential_refs from
      -- existing revisions. Any ref shared across multiple connection resources
      -- is deliberately NOT assigned so operators can resolve the ambiguity.
      WITH refs AS (
        SELECT DISTINCT
          r.id AS resource_id,
          r.owner_id,
          rev.settings->>'credential_ref' AS credential_ref
        FROM core_resources r
        JOIN core_revisions rev ON rev.resource_id = r.id
        WHERE r.kind = 'connection'
          AND rev.settings ? 'credential_ref'
          AND rev.settings->>'credential_ref' ~ '^security:[a-zA-Z0-9_-]{1,96}$'
      ),
      ref_counts AS (
        SELECT credential_ref, COUNT(DISTINCT resource_id) AS resource_cnt
        FROM refs
        GROUP BY credential_ref
      ),
      res_counts AS (
        SELECT resource_id, COUNT(DISTINCT credential_ref) AS ref_cnt
        FROM refs
        GROUP BY resource_id
      )
      INSERT INTO core_resource_credentials (resource_id, credential_ref, allocated_by)
      SELECT refs.resource_id, refs.credential_ref, refs.owner_id
      FROM refs
      JOIN ref_counts ON ref_counts.credential_ref = refs.credential_ref AND ref_counts.resource_cnt = 1
      JOIN res_counts ON res_counts.resource_id = refs.resource_id AND res_counts.ref_cnt = 1
      ON CONFLICT DO NOTHING;
    SQL
  end

  def down
    raise ActiveRecord::IrreversibleMigration, "Credential ownership records are immutable"
  end
end
