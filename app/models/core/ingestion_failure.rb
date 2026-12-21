module Core
  class IngestionFailure < ApplicationRecord
    self.table_name = "core_ingestion_failures"

    def self.record!(user_id, reason)
      upsert({ user_id: user_id, reason: reason, bucket: Time.current.utc.beginning_of_hour },
        unique_by: [:user_id, :reason, :bucket],
        on_duplicate: Arel.sql("occurrences = LEAST(core_ingestion_failures.occurrences, 999999) + 1"))
    end
  end
end
