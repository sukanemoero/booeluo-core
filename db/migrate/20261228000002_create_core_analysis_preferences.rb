class CreateCoreAnalysisPreferences < ActiveRecord::Migration[8.1]
  def up
    execute <<~SQL
      CREATE TABLE core_analysis_preferences (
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
      CREATE INDEX ON core_analysis_preferences(resource_id, revision_id);
    SQL
  end

  def down
    drop_table :core_analysis_preferences
  end
end
