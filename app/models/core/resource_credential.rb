module Core
  class ResourceCredential < ApplicationRecord
    self.table_name = "core_resource_credentials"
    self.primary_key = "resource_id"

    belongs_to :resource, class_name: "Core::Resource"

    def self.allocate_for!(resource, actor_id:)
      existing = find_by(resource_id: resource.id)
      return existing if existing

      ref = "security:conn_#{resource.id}_#{SecureRandom.hex(12)}"
      create!(resource_id: resource.id, credential_ref: ref, allocated_by: actor_id)
    end
  end
end
