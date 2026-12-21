module Core
  class Group < ApplicationRecord
    self.table_name = "core_groups"

    has_many :memberships
    has_many :accounts, through: :memberships
  end
end
