class AddCoreRegistryRenameAudit < ActiveRecord::Migration[8.1]
  def up
    execute <<~SQL
      DO $$
      DECLARE
        constraint_name text;
      BEGIN
        SELECT con.conname INTO constraint_name
        FROM pg_constraint con
        JOIN pg_class rel ON rel.oid = con.conrelid
        JOIN pg_namespace nsp ON nsp.oid = rel.relnamespace
        WHERE nsp.nspname = current_schema()
          AND rel.relname = 'core_audit_events'
          AND con.contype = 'c'
          AND pg_get_constraintdef(con.oid) LIKE '%action%';
        IF constraint_name IS NOT NULL THEN
          EXECUTE format('ALTER TABLE core_audit_events DROP CONSTRAINT %I', constraint_name);
        END IF;
      END $$;

      ALTER TABLE core_audit_events
        ADD CONSTRAINT core_audit_events_action_check
        CHECK (action IN ('create', 'revise', 'activate', 'archive', 'grant', 'revoke', 'rename'));

      CREATE OR REPLACE FUNCTION core_check_resource_change() RETURNS trigger LANGUAGE plpgsql AS $$
      BEGIN
        IF OLD.archived_at IS NOT NULL OR NEW.generation <> OLD.generation + 1 OR
           (NEW.id, NEW.owner_id, NEW.kind) IS DISTINCT FROM (OLD.id, OLD.owner_id, OLD.kind) OR
           (NEW.archived_at IS NOT NULL AND NEW.active_revision_id IS DISTINCT FROM OLD.active_revision_id) OR
           (NEW.name IS DISTINCT FROM OLD.name AND (
             NEW.active_revision_id IS DISTINCT FROM OLD.active_revision_id OR
             NEW.archived_at IS DISTINCT FROM OLD.archived_at OR
             length(btrim(NEW.name)) = 0 OR
             btrim(NEW.name) <> NEW.name OR
             length(NEW.name) > 120 OR
             NEW.name ~ '[[:cntrl:]]'
           )) THEN
          RAISE EXCEPTION 'Invalid Core resource update';
        END IF;
        RETURN NEW;
      END;
      $$;
    SQL
  end

  def down
    raise ActiveRecord::IrreversibleMigration, "Export and preserve audit history before rollback"
  end
end
