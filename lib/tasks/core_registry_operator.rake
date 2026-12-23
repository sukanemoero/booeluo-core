namespace :core do
  namespace :registry do
    operator_actor = lambda do |value|
      role = ENV["CORE_REGISTRY_OPERATOR_ROLE"]
      access = ApplicationRecord.with_connection do |db|
        db.select_value("SELECT current_user") == role &&
          db.select_value("SELECT has_table_privilege(current_user, 'core_registry_import_resources', 'INSERT')")
      end
      abort "Core registry operator role is not authorized" unless role.present? && access &&
        ENV["CORE_REGISTRY_OPERATOR"] == "enabled"

      User.find(Integer(value, 10))
    end

    desc "Archive a resource after reviewed operator authorization"
    task :archive, [:actor_id, :resource_id, :generation] => :environment do |_, args|
      actor = operator_actor.call(args.fetch(:actor_id))
      resource_id = Integer(args.fetch(:resource_id), 10)
      Core::Registry.new(actor).archive!(resource_id, generation: Integer(args.fetch(:generation), 10))
      puts "Archived resource #{resource_id}"
    end

    desc "Grant or revoke an exact permission (principal is user or group)"
    task :permission, [:actor_id, :resource_id, :generation, :permission, :principal, :principal_id, :change] => :environment do |_, args|
      actor = operator_actor.call(args.fetch(:actor_id))
      principal = { "user" => :user_id, "group" => :group_id }.fetch(args.fetch(:principal))
      revoke = { "grant" => false, "revoke" => true }.fetch(args.fetch(:change))
      Core::Registry.new(actor).change_grant!(Integer(args.fetch(:resource_id), 10),
        generation: Integer(args.fetch(:generation), 10), permission: args.fetch(:permission),
        revoke: revoke, **{ principal => Integer(args.fetch(:principal_id), 10) })
    end

    desc "Export a redacted registry dependency graph as JSON"
    task :export, [:actor_id, :resource_id] => :environment do |_, args|
      actor = operator_actor.call(args.fetch(:actor_id))
      puts JSON.pretty_generate(Core::RegistryTransfer.new(actor).export!(resource_id: Integer(args.fetch(:resource_id), 10)))
    end

    desc "Validate or import registry JSON and an out-of-band credential reference map"
    task :import, [:actor_id, :source, :mode] => :environment do |_, args|
      actor = operator_actor.call(args.fetch(:actor_id))
      dry_run = { "check" => true, "apply" => false }.fetch(args.fetch(:mode))
      read_json = lambda do |name|
        content = File.binread(ENV.fetch(name), 1.megabyte + 1)
        abort "Registry input larger than 1 MiB" if content.bytesize > 1.megabyte
        JSON.parse(content, max_nesting: 16)
      end
      result = Core::RegistryTransfer.new(actor).import!(source: args.fetch(:source), approved_owner_id: actor.id,
        document: read_json.call("CORE_REGISTRY_IMPORT_FILE"), credential_refs: read_json.call("CORE_REGISTRY_REFS_FILE"), dry_run: dry_run)
      puts JSON.pretty_generate(result)
    end
  end
end
