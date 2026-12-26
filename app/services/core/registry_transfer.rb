module Core
  class RegistryTransfer
    SOURCE_ID = /\A[a-zA-Z0-9][a-zA-Z0-9_.:-]{0,95}\z/
    MAX_REVISIONS = 100

    class ResourceMapping < ApplicationRecord
      self.table_name = "core_registry_import_resources"
      self.primary_key = [:source, :source_resource_id]
    end

    class RevisionMapping < ApplicationRecord
      self.table_name = "core_registry_import_revisions"
      self.primary_key = [:source, :source_revision_id]
    end

    def initialize(actor)
      @actor = actor
      @registry = Registry.new(actor)
    end

    def export!(resource_id:, revision_id: nil)
      snapshot = Snapshot.new(@actor)
      revisions = if revision_id
        snapshot.revision!(resource_id, revision_id)
      else
        snapshot.active!(resource_id, permission: "view")
      end
      records = revisions.sort_by { |revision| [Resource::KINDS.index(revision.kind), revision.id] }.map do |revision|
        settings = RegistryConfig.public_settings(revision.kind, revision.settings).except("credential_configured")
        bindings = Snapshot.bindings(revision).map do |binding|
          binding.except("model_revision_id").merge("model_source_revision_id" => binding.fetch("model_revision_id").to_s)
        end
        { "source_resource_id" => revision.resource_id.to_s, "source_revision_id" => revision.id.to_s,
          "kind" => revision.kind, "name" => revision[:snapshot_name], "settings" => settings,
          "dependency_source_revision_id" => revision.dependency_id&.to_s, "bindings" => bindings }
      end
      { "format_version" => 1, "revisions" => records }
    end

    # The caller supplies an independently approved native owner and credential
    # references out of band. Exported documents cannot provide either.
    def import!(source:, document:, approved_owner_id:, credential_refs: {}, dry_run: false)
      raise ActiveRecord::RecordNotFound unless approved_owner_id.is_a?(Integer) && @actor&.id == approved_owner_id
      source_id!(source)
      fields!(document, %w[format_version revisions])
      rows = document.fetch("revisions")
      invalid! unless document.fetch("format_version").eql?(1) && rows.is_a?(Array) &&
        rows.length.between?(1, MAX_REVISIONS) && [true, false].include?(dry_run)

      rows.each { |row| validate_row!(row) }
      ids = rows.pluck("source_revision_id")
      connection_ids = rows.select { |row| row.fetch("kind") == "connection" }.pluck("source_revision_id")
      invalid! unless ids.uniq == ids && credential_refs.is_a?(Hash) && credential_refs.keys.to_set == connection_ids.to_set

      result = @registry.with_actor! do
        lock_source!(source)
        ordered = rows.each_with_index.sort_by { |row, index| [Resource::KINDS.index(row.fetch("kind")), index] }
        mappings = ordered.to_h do |row, _index|
          source_revision_id = row.fetch("source_revision_id")
          [source_revision_id, import_row!(source, row, credential_refs[source_revision_id])]
        end
        raise ActiveRecord::Rollback if dry_run

        mappings
      end
      dry_run ? { "validated_revisions" => rows.length } : result
    end

    private

    def lock_source!(source)
      Resource.with_connection do |connection|
        connection.execute("SELECT pg_advisory_xact_lock(1742, hashtext(#{connection.quote(source)}))")
      end
    end

    def validate_row!(row)
      fields!(row, %w[source_resource_id source_revision_id kind name settings dependency_source_revision_id bindings])
      source_id!(row.fetch("source_resource_id"))
      source_id!(row.fetch("source_revision_id"))
      invalid! unless Resource::KINDS.include?(row.fetch("kind")) && row.fetch("settings").is_a?(Hash) &&
        !row.fetch("settings").key?("credential_ref")

      dependency = row.fetch("dependency_source_revision_id")
      source_id!(dependency) unless dependency.nil?
      bindings = row.fetch("bindings")
      invalid! unless bindings.is_a?(Array) && bindings.length <= Snapshot::MAX_BINDINGS

      bindings.each do |binding|
        invalid! unless binding.is_a?(Hash) &&
          (%w[model_source_revision_id role priority] - binding.keys).empty? &&
          (binding.keys - %w[model_source_revision_id role priority required overrides]).empty?
        source_id!(binding.fetch("model_source_revision_id"))
      end
    end

    def import_row!(source, row, credential_ref)
      source_resource_id = row.fetch("source_resource_id")
      source_revision_id = row.fetch("source_revision_id")
      name = row.fetch("name")
      kind = row.fetch("kind")
      settings = row.fetch("settings")
      settings = settings.merge("credential_ref" => credential_ref) if kind == "connection"
      RegistryConfig.validate!(kind, settings)
      dependency_id = mapped_revision_id(source, row.fetch("dependency_source_revision_id"))
      bindings = row.fetch("bindings").map do |binding|
        binding.except("model_source_revision_id").merge(
          "model_revision_id" => mapped_revision_id(source, binding.fetch("model_source_revision_id")),
          "required" => binding.fetch("required", true), "overrides" => binding.fetch("overrides", {}))
      end

      mapping = ResourceMapping.find_by(source: source, source_resource_id: source_resource_id)
      known_revision = RevisionMapping.find_by(source: source, source_revision_id: source_revision_id)
      if mapping
        resource = Resource.permitted(@actor, "view", include_archived: true)
          .where(owner_id: @actor.id).find(mapping.resource_id)
        raise Registry::Stale unless resource.name == name && resource.kind == kind
      end
      if known_revision
        raise Registry::Stale unless mapping && known_revision.resource_id == mapping.resource_id

        revision = Revision.find(known_revision.revision_id)
        assert_unchanged!(revision, settings, dependency_id, bindings)
      elsif mapping
        resource, revision = @registry.revise!(resource.id, generation: resource.generation,
          settings: settings, dependency_id: dependency_id, bindings: bindings)
      else
        resource, revision = @registry.create!(name: name, kind: kind,
          settings: settings, dependency_id: dependency_id, bindings: bindings,
          approved_credential_ref: (credential_ref if kind == "connection"))
        ResourceMapping.create!(source: source, source_resource_id: source_resource_id, resource_id: resource.id)
      end

      unless known_revision
        RevisionMapping.create!(source: source, source_resource_id: source_resource_id,
          source_revision_id: source_revision_id, resource_id: resource.id, revision_id: revision.id)
      end
      { "resource_id" => resource.id, "revision_id" => revision.id }
    end

    def mapped_revision_id(source, source_revision_id)
      return unless source_revision_id

      visible = Resource.permitted(@actor, "view", include_archived: true).select(:id)
      RevisionMapping.where(source: source, resource_id: visible)
        .find_by!(source_revision_id: source_revision_id).revision_id
    end

    def assert_unchanged!(revision, settings, dependency_id, bindings)
      recorded = ProfileBinding.where(profile_revision_id: revision.id).limit(Snapshot::MAX_BINDINGS + 1)
        .map { |binding| binding.attributes.slice("model_revision_id", "role", "priority", "required", "overrides") }
      unless revision.settings == settings && revision.dependency_id == dependency_id &&
          recorded.length == bindings.length && recorded.to_set == bindings.to_set
        raise Registry::Stale
      end
    end

    def source_id!(id)
      invalid! unless id.is_a?(String) && id.match?(SOURCE_ID)
    end

    def fields!(hash, fields)
      invalid! unless hash.is_a?(Hash) && hash.keys.to_set == fields.to_set
    end

    def invalid!
      raise Registry::Invalid, "invalid registry transfer document"
    end
  end
end
