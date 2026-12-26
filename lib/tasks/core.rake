namespace :core do
  operate = lambda do |&operation|
    operator = Core::AccountOperator.new(operator_ref: ENV.fetch("CORE_ACCOUNT_OPERATOR_REF"),
      evidence_ref: ENV.fetch("CORE_ACCOUNT_EVIDENCE_REF"))
    record = operation.call(operator)
    if record.is_a?(Core::Account)
      puts "user_id=#{record.user_id} state=#{record.state}"
    else
      puts "group_id=#{record.id}"
    end
  rescue Core::AccountOperator::Disabled, Core::AccountOperator::Invalid => error
    abort error.message
  rescue KeyError, ArgumentError
    abort "missing or invalid operator inputs"
  rescue ActiveRecord::RecordNotFound
    abort "account, identity, or group not found"
  rescue ActiveRecord::ActiveRecordError
    abort "account operation could not be recorded"
  end

  tuple = -> { { issuer: ENV.fetch("CORE_VERIFIED_ISSUER"), subject: ENV.fetch("CORE_VERIFIED_SUBJECT") } }
  native_id = ->(args) { Integer(args.fetch(:user_id), 10) }
  group_id = ->(args) { Integer(args.fetch(:group_id), 10) }

  namespace :account do
    desc "Stage an existing native user for reviewed Security linking"
    task :stage, [:user_id] => :environment do |_, args|
      operate.call { |operator| operator.stage!(user_id: native_id.call(args)) }
    end

    desc "Mark an unsuccessful ownership review (pending accounts only)"
    task :fail, [:user_id] => :environment do |_, args|
      operate.call { |operator| operator.fail!(user_id: native_id.call(args)) }
    end

    desc "Link an existing native user after documented verification"
    task :link, [:user_id] => :environment do |_, args|
      operate.call { |operator| operator.link!(user_id: native_id.call(args), **tuple.call) }
    end

    desc "Provision a new non-privileged native user after documented verification"
    task provision: :environment do
      operate.call { |operator| operator.provision!(name: ENV.fetch("CORE_NATIVE_NAME"), **tuple.call) }
    end

    desc "Provision the initial platform admin account idempotently (first bootstrap only)"
    task provision_admin: :environment do
      operate.call do |operator|
        operator.provision_admin!(
          name: ENV.fetch("CORE_NATIVE_NAME"),
          installation_id: ENV.fetch("CORE_INSTALLATION_ID"),
          **tuple.call
        )
      end
    end

    desc "Suspend an account and revoke its Core sessions"
    task :suspend, [:user_id] => :environment do |_, args|
      operate.call { |operator| operator.suspend!(user_id: native_id.call(args)) }
    end

    desc "Revoke an exact verified identity without releasing its tuple"
    task :unlink, [:user_id] => :environment do |_, args|
      operate.call { |operator| operator.unlink!(user_id: native_id.call(args), **tuple.call) }
    end

    desc "Reactivate an existing exact identity after a new ownership review"
    task :reactivate, [:user_id] => :environment do |_, args|
      operate.call { |operator| operator.reactivate!(user_id: native_id.call(args), **tuple.call) }
    end
  end

  namespace :group do
    desc "Create a Core group"
    task create: :environment do
      operate.call { |operator| operator.create_group!(name: ENV.fetch("CORE_GROUP_NAME")) }
    end

    desc "Add an active account to a Core group"
    task :add_member, [:group_id, :user_id] => :environment do |_, args|
      operate.call { |operator| operator.add_member!(group_id: group_id.call(args), user_id: native_id.call(args)) }
    end

    desc "Remove an account from a Core group"
    task :remove_member, [:group_id, :user_id] => :environment do |_, args|
      operate.call { |operator| operator.remove_member!(group_id: group_id.call(args), user_id: native_id.call(args)) }
    end
  end

  namespace :session do
    desc "Remove expired opaque sessions and authorization flows in bounded batches"
    task prune: :environment do
      now = Time.current
      Core::Session.where("expires_at <= ? OR idle_until <= ?", now, now)
        .in_batches(of: 500).delete_all
      Core::Oidc::Flow.where(expires_at: ..now).in_batches(of: 500).delete_all
    end
  end
end
