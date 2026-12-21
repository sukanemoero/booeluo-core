module Core
  class Account < ApplicationRecord
    self.table_name = "core_accounts"
    self.primary_key = "user_id"

    belongs_to :user

    def self.active_user(user_id)
      joins(:user).where(state: "active").find_by(user_id: user_id)&.user
    end

    # Only a reviewed operator/process with verified ownership evidence may call
    # this entry point. An OIDC callback alone never links a legacy account.
    def self.link_verified!(user_id:, issuer:, subject:)
      transaction do
        User.lock.find(user_id)
        account = find_or_create_by!(user_id: user_id)
        raise ArgumentError, "account suspended" if account.state == "suspended"

        identity = Core::Identity.find_or_create_by!(issuer: issuer, subject: subject) do |record|
          record.user_id = user_id
        end
        raise ArgumentError, "identity already linked" unless identity.user_id == user_id

        account.update!(state: "active")
        account
      end
    end

    def suspend!
      with_lock do
        update!(state: "suspended")
        Core::Session.where(user_id: user_id).delete_all
      end
    end
  end
end
