module Core
  class Account < ApplicationRecord
    self.table_name = "core_accounts"
    self.primary_key = "user_id"

    belongs_to :user
    has_many :identities, foreign_key: :user_id
    has_many :memberships, foreign_key: :user_id
    has_many :groups, through: :memberships

    scope :active, -> { where(state: "active") }

    def self.active_user(user_id)
      User.where(id: active.where(user_id: user_id).select(:user_id)).take
    end
  end
end
