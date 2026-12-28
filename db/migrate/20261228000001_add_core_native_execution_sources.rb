class AddCoreNativeExecutionSources < ActiveRecord::Migration[8.1]
  def up
    add_column :core_execution_redemptions, :job_id, :string, limit: 128
    add_column :core_execution_redemptions, :snapshot_id, :string, limit: 71
    add_column :core_execution_redemptions, :subject_issuer, :text
    add_column :core_execution_redemptions, :subject_id, :text
    add_column :core_execution_redemptions, :workload_identity, :text
    add_column :core_execution_redemptions, :revision_ids, :jsonb
    add_index :core_execution_redemptions, [:job_id, :snapshot_id], name: "core_redemption_job_snapshot"
    execute <<~SQL
      CREATE TABLE core_native_execution_sources (
        job_id uuid PRIMARY KEY,
        snapshot_id text NOT NULL CHECK (snapshot_id ~ '^sha256:[0-9a-f]{64}$'),
        actor_id integer NOT NULL REFERENCES core_accounts (user_id),
        subject_issuer text NOT NULL,
        subject_id text NOT NULL,
        workload_identity text NOT NULL,
        revision_ids jsonb NOT NULL CHECK (jsonb_typeof(revision_ids) = 'array'),
        source jsonb NOT NULL CHECK (jsonb_typeof(source) = 'object'),
        created_at timestamptz NOT NULL DEFAULT clock_timestamp()
      );
      CREATE FUNCTION core_native_execution_source_immutable() RETURNS trigger
      LANGUAGE plpgsql AS $$
      BEGIN
        RAISE EXCEPTION 'native execution source is immutable';
      END;
      $$;
      CREATE TRIGGER core_native_execution_source_immutable
        BEFORE UPDATE OR DELETE ON core_native_execution_sources
        FOR EACH ROW EXECUTE FUNCTION core_native_execution_source_immutable();
    SQL
  end

  def down
    raise ActiveRecord::IrreversibleMigration, "Native execution pins cannot be discarded by schema downgrade"
  end
end
