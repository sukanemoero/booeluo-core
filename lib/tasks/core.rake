namespace :core do
  namespace :account do
    desc "Stage an existing native user for reviewed Security linking"
    task :stage, [:user_id] => :environment do |_, args|
      user = User.find(Integer(args.fetch(:user_id), 10))
      account = Core::Account.find_or_create_by!(user_id: user.id)
      puts "user_id=#{account.user_id} state=#{account.state}"
    end

    desc "Mark an unsuccessful ownership review (pending accounts only)"
    task :fail, [:user_id] => :environment do |_, args|
      account = Core::Account.find(Integer(args.fetch(:user_id), 10))
      account.with_lock do
        abort "Account is not pending" unless account.state == "pending"

        account.update!(state: "failed")
      end
      puts "user_id=#{account.user_id} state=#{account.state}"
    end

    desc "Link an existing native user after documented verification"
    task :link, [:user_id] => :environment do |_, args|
      account = Core::Account.link_verified!(user_id: Integer(args.fetch(:user_id), 10),
        issuer: ENV.fetch("CORE_VERIFIED_ISSUER"), subject: ENV.fetch("CORE_VERIFIED_SUBJECT"))
      puts "user_id=#{account.user_id} state=#{account.state}"
    end

    desc "Suspend an account and revoke its Core sessions"
    task :suspend, [:user_id] => :environment do |_, args|
      account = Core::Account.find(Integer(args.fetch(:user_id), 10))
      account.suspend!
      puts "user_id=#{account.user_id} state=#{account.state}"
    end
  end

  namespace :session do
    desc "Remove expired opaque sessions in bounded batches"
    task prune: :environment do
      now = Time.current
      Core::Session.where("expires_at <= ? OR idle_until <= ?", now, now)
        .in_batches(of: 500).delete_all
    end
  end
end
