class AddSearchPreferencesAndCompareSlots < ActiveRecord::Migration[8.1]
  def up
    execute <<~SQL
      CREATE TABLE core_search_preferences (
        user_id integer PRIMARY KEY REFERENCES core_accounts(user_id),
        generation bigint NOT NULL DEFAULT 0 CHECK (generation BETWEEN 0 AND 9007199254740991),
        resource_id bigint,
        revision_id bigint,
        profile_kind text GENERATED ALWAYS AS
          (CASE WHEN revision_id IS NOT NULL THEN 'profile'::text END) STORED,
        updated_at timestamptz NOT NULL DEFAULT now(),
        FOREIGN KEY (resource_id, revision_id) REFERENCES core_revisions(resource_id, id) MATCH FULL,
        FOREIGN KEY (revision_id, profile_kind) REFERENCES core_revisions(id, kind) MATCH FULL
      );
      CREATE INDEX ON core_search_preferences(resource_id, revision_id);

      CREATE TABLE core_native_execution_source_slots (
        job_id uuid NOT NULL REFERENCES core_native_execution_sources(job_id),
        slot text NOT NULL CHECK (slot IN ('secondary')),
        snapshot_id text NOT NULL CHECK (snapshot_id ~ '^sha256:[0-9a-f]{64}$'),
        actor_id integer NOT NULL REFERENCES core_accounts(user_id),
        subject_issuer text NOT NULL,
        subject_id text NOT NULL,
        workload_identity text NOT NULL,
        revision_ids jsonb NOT NULL CHECK (jsonb_typeof(revision_ids) = 'array'),
        source jsonb NOT NULL CHECK (jsonb_typeof(source) = 'object'),
        created_at timestamptz NOT NULL DEFAULT clock_timestamp(),
        PRIMARY KEY (job_id, slot)
      );
      CREATE TRIGGER core_native_execution_source_slot_immutable
        BEFORE UPDATE OR DELETE ON core_native_execution_source_slots
        FOR EACH ROW EXECUTE FUNCTION core_native_execution_source_immutable();

      ALTER TABLE core_authz_outbox DROP CONSTRAINT IF EXISTS core_authz_outbox_event_type_check;
      ALTER TABLE core_authz_outbox ADD CONSTRAINT core_authz_outbox_event_type_check
        CHECK (event_type IN (
          'grant.granted',
          'grant.revoked',
          'resource.archived',
          'account.suspended',
          'identity.unlinked',
          'group.member_removed',
          'source.invalidated'
        ));
    SQL
  end

  def down
    raise ActiveRecord::IrreversibleMigration, "Search preferences and native execution source slots are irreversible"
  end
end
