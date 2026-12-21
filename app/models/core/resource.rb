module Core
  class Resource < ApplicationRecord
    self.table_name = "core_resources"

    KINDS = %w[connection model profile strategy].freeze
    PERMISSIONS = %w[view use edit delete share manage].freeze

    belongs_to :active_revision, class_name: "Core::Revision", optional: true

    def self.permitted(user, permission)
      return none unless user && !user.is_anonymous? && user.is_member_or_higher? &&
        PERMISSIONS.include?(permission) && Core::Account.exists?(user_id: user.id, state: "active")

      groups = Core::Membership.where(user_id: user.id).select(:group_id)
      allowed = Core::Grant.where(permission: permission)
      grants = allowed.where(user_id: user.id).or(allowed.where(group_id: groups))
      where(archived_at: nil).where(owner_id: user.id).or(where(archived_at: nil, id: grants.select(:resource_id)))
    end
  end
end
