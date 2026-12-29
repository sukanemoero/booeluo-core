module Core
  class SearchPreference < ApplicationRecord
    self.table_name = "core_search_preferences"
    self.primary_key = "user_id"

    belongs_to :account, class_name: "Core::Account", foreign_key: :user_id
  end
end
