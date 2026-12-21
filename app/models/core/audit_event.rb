module Core
  class AuditEvent < ApplicationRecord
    self.table_name = "core_audit_events"
  end
end
