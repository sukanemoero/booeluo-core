module Core
  class Membership < ApplicationRecord
    self.table_name = "core_memberships"
    self.primary_key = [:group_id, :user_id]
  end
end
