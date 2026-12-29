module Core
  class NativeExecutionSourceSlot < ApplicationRecord
    self.table_name = "core_native_execution_source_slots"
    self.primary_key = [:job_id, :slot]
  end
end
