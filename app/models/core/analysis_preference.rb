module Core
  class AnalysisPreference < ApplicationRecord
    self.table_name = "core_analysis_preferences"
    self.primary_key = "user_id"

    belongs_to :account, class_name: "Core::Account", foreign_key: :user_id
  end
end
