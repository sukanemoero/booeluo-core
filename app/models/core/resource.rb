module Core
  class Resource < ApplicationRecord
    self.table_name = "core_resources"

    KINDS = %w[connection model profile strategy].freeze
    PERMISSIONS = %w[view use edit delete share manage].freeze

    belongs_to :active_revision, class_name: "Core::Revision", optional: true

    def self.permitted(user, permission, include_archived: false, authenticated: nil)
      return none unless user && !user.is_anonymous? && PERMISSIONS.include?(permission)

      members = User.where(id: user.id, level: User.get_user_level(:member)..).select(:id)
      active = Account.where(user_id: members, state: "active")
      active = active.where(user_id: authenticated.select(:user_id)) if authenticated
      groups = Core::Membership.where(user_id: user.id).select(:group_id)
      allowed = Core::Grant.where(permission: permission)
      grants = allowed.where(user_id: user.id).or(allowed.where(group_id: groups))
      permitted = where(owner_id: user.id).or(where(id: grants.select(:resource_id))).where(active.arel.exists)
      # A pause applies to every historical dependency as well as the active revision.
      # View and management must remain available so an owner can investigate and resume.
      permitted = permitted.where(paused: false) if permission == "use"
      include_archived && permission == "view" ? permitted : permitted.where(archived_at: nil)
    end
  end
end
