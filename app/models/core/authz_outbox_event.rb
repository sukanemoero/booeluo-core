module Core
  class AuthzOutboxEvent < ApplicationRecord
    self.table_name = "core_authz_outbox"

    TYPES = %w[
      grant.granted
      grant.revoked
      resource.archived
      resource.paused
      resource.resumed
      account.suspended
      identity.unlinked
      group.member_removed
      source.invalidated
    ].freeze

    def self.emit!(event_type, resource_id: nil, user_id: nil, group_id: nil, generation: nil)
      raise ArgumentError, "invalid authz outbox event type" unless TYPES.include?(event_type)

      create!(
        event_type: event_type,
        resource_id: resource_id,
        user_id: user_id,
        group_id: group_id,
        generation: generation
      )
    end
  end
end
