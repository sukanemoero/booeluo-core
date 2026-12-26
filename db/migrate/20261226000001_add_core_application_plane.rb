class AddCoreApplicationPlane < ActiveRecord::Migration[8.1]
  def up
    execute <<~SQL
      CREATE TABLE IF NOT EXISTS core_bootstrap_state (
        id integer PRIMARY KEY CHECK (id = 1),
        state text NOT NULL CHECK (state IN ('pending', 'active', 'failed')),
        installation_id text NOT NULL CHECK (octet_length(installation_id) BETWEEN 1 AND 128),
        admin_user_id integer REFERENCES users(id),
        admin_issuer text CHECK (admin_issuer IS NULL OR octet_length(admin_issuer) BETWEEN 1 AND 512),
        admin_subject text CHECK (admin_subject IS NULL OR octet_length(admin_subject) BETWEEN 1 AND 255),
        evidence_ref text CHECK (evidence_ref IS NULL OR octet_length(evidence_ref) BETWEEN 1 AND 128),
        created_at timestamptz NOT NULL DEFAULT now(),
        updated_at timestamptz NOT NULL DEFAULT now()
      );

      CREATE TABLE IF NOT EXISTS core_authz_outbox (
        id bigserial PRIMARY KEY,
        event_type text NOT NULL CHECK (event_type IN (
          'grant.granted',
          'grant.revoked',
          'resource.archived',
          'account.suspended',
          'identity.unlinked',
          'group.member_removed'
        )),
        resource_id bigint,
        user_id integer,
        group_id bigint,
        generation bigint,
        occurred_at timestamptz NOT NULL DEFAULT now(),
        published_at timestamptz
      );

      CREATE INDEX IF NOT EXISTS index_core_authz_outbox_unpublished
        ON core_authz_outbox (id)
        WHERE published_at IS NULL;
    SQL
  end

  def down
    raise ActiveRecord::IrreversibleMigration, "Application plane tables are irreversible"
  end
end
