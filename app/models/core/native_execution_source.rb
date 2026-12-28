module Core
  class NativeExecutionSource < ApplicationRecord
    self.table_name = "core_native_execution_sources"
    self.primary_key = "job_id"
  end
end
