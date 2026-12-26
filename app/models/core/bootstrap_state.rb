module Core
  class BootstrapState < ApplicationRecord
    self.table_name = "core_bootstrap_state"

    STATES = %w[pending active failed].freeze
  end
end
