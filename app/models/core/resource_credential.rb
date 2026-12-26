module Core
  class ResourceCredential < ApplicationRecord
    self.table_name = "core_resource_credentials"
    self.primary_key = "resource_id"

    CREDENTIAL_REF = /\Asecurity:[a-zA-Z0-9_-]{1,96}\z/

    belongs_to :resource, class_name: "Core::Resource"

    def self.allocate_for!(resource, actor_id:, approved_ref: nil)
      existing = find_by(resource_id: resource.id)
      return existing if existing

      ref = if approved_ref.nil?
        "security:conn_#{resource.id}_#{SecureRandom.hex(12)}"
      else
        unless approved_ref.is_a?(String) && approved_ref.match?(CREDENTIAL_REF)
          raise Registry::Invalid, "invalid approved credential reference"
        end
        approved_ref
      end
      create!(resource_id: resource.id, credential_ref: ref, allocated_by: actor_id)
    end
  end
end
