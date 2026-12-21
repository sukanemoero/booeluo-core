class HardenCoreRegistry < ActiveRecord::Migration[8.1]
  def up
    execute <<~SQL
      ALTER TABLE core_revisions ADD COLUMN binding_transaction text;

      CREATE FUNCTION core_seal_profile_revision() RETURNS trigger LANGUAGE plpgsql AS $$
      DECLARE binding_count integer;
      BEGIN
        SELECT count(*) INTO binding_count FROM (
          SELECT 1 FROM core_profile_bindings WHERE profile_revision_id = NEW.id LIMIT 17
        ) bindings;
        IF binding_count NOT BETWEEN 1 AND 16 THEN
          RAISE EXCEPTION 'Invalid Core profile binding count';
        END IF;
        NEW.binding_transaction := pg_current_xact_id()::text;
        RETURN NEW;
      END;
      $$;
      CREATE TRIGGER core_profile_revision_seal BEFORE INSERT ON core_revisions
        FOR EACH ROW WHEN (NEW.kind = 'profile') EXECUTE FUNCTION core_seal_profile_revision();

      CREATE FUNCTION core_verify_binding_transaction() RETURNS trigger LANGUAGE plpgsql AS $$
      BEGIN
        IF NOT EXISTS (
          SELECT 1 FROM core_revisions
          WHERE id = NEW.profile_revision_id AND binding_transaction = pg_current_xact_id()::text
        ) THEN
          RAISE EXCEPTION 'Core bindings must be written with their profile revision';
        END IF;
        RETURN NULL;
      END;
      $$;
      CREATE CONSTRAINT TRIGGER core_binding_transaction AFTER INSERT ON core_profile_bindings
        DEFERRABLE INITIALLY DEFERRED FOR EACH ROW EXECUTE FUNCTION core_verify_binding_transaction();

      CREATE FUNCTION core_check_resource_change() RETURNS trigger LANGUAGE plpgsql AS $$
      BEGIN
        IF OLD.archived_at IS NOT NULL OR NEW.generation <> OLD.generation + 1 OR
           (NEW.id, NEW.owner_id, NEW.kind, NEW.name) IS DISTINCT FROM (OLD.id, OLD.owner_id, OLD.kind, OLD.name) OR
           (NEW.archived_at IS NOT NULL AND NEW.active_revision_id IS DISTINCT FROM OLD.active_revision_id) THEN
          RAISE EXCEPTION 'Invalid Core resource update';
        END IF;
        RETURN NEW;
      END;
      $$;
      CREATE TRIGGER core_resource_change BEFORE UPDATE ON core_resources
        FOR EACH ROW EXECUTE FUNCTION core_check_resource_change();

      ALTER TABLE core_audit_events ADD COLUMN generation bigint CHECK (generation >= 0);
      ALTER TABLE core_audit_events ADD COLUMN revision_id bigint;
      ALTER TABLE core_audit_events ADD FOREIGN KEY (resource_id, revision_id)
        REFERENCES core_revisions (resource_id, id);
      ALTER TABLE core_audit_events ADD CHECK (
        generation IS NULL OR (revision_id IS NOT NULL) = (action IN ('create', 'revise', 'activate'))
      );
      CREATE UNIQUE INDEX core_audit_resource_generation ON core_audit_events (resource_id, generation)
        WHERE generation IS NOT NULL;
      CREATE INDEX core_resources_kind_id ON core_resources (kind, id);

      CREATE TABLE core_registry_import_resources (
        source text NOT NULL CHECK (source ~ '^[a-zA-Z0-9][a-zA-Z0-9_.:-]{0,95}$'),
        source_resource_id text NOT NULL CHECK (source_resource_id ~ '^[a-zA-Z0-9][a-zA-Z0-9_.:-]{0,95}$'),
        resource_id bigint NOT NULL UNIQUE REFERENCES core_resources,
        PRIMARY KEY (source, source_resource_id),
        UNIQUE (source, source_resource_id, resource_id)
      );
      CREATE TABLE core_registry_import_revisions (
        source text NOT NULL,
        source_resource_id text NOT NULL,
        source_revision_id text NOT NULL CHECK (source_revision_id ~ '^[a-zA-Z0-9][a-zA-Z0-9_.:-]{0,95}$'),
        resource_id bigint NOT NULL,
        revision_id bigint NOT NULL UNIQUE,
        PRIMARY KEY (source, source_revision_id),
        FOREIGN KEY (source, source_resource_id, resource_id)
          REFERENCES core_registry_import_resources (source, source_resource_id, resource_id),
        FOREIGN KEY (resource_id, revision_id) REFERENCES core_revisions (resource_id, id)
      );
      CREATE INDEX core_registry_import_revision_resource
        ON core_registry_import_revisions (source, source_resource_id, resource_id);
      CREATE TRIGGER core_import_resource_immutable BEFORE UPDATE OR DELETE ON core_registry_import_resources
        FOR EACH ROW EXECUTE FUNCTION core_immutable_record();
      CREATE TRIGGER core_import_revision_immutable BEFORE UPDATE OR DELETE ON core_registry_import_revisions
        FOR EACH ROW EXECUTE FUNCTION core_immutable_record();
    SQL
  end

  def down
    raise ActiveRecord::IrreversibleMigration, "Preserve Core registry history and source mappings before rollback"
  end
end
