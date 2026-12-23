module Core
  class ProfileBinding < ApplicationRecord
    self.table_name = "core_profile_bindings"
    self.primary_key = [:profile_revision_id, :role, :priority]
  end
end
