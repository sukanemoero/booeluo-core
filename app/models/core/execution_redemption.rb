module Core
  class ExecutionRedemption < ApplicationRecord
    self.table_name = "core_execution_redemptions"
    self.primary_key = "token_digest"
  end
end
