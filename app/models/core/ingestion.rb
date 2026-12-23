module Core
  class Ingestion < ApplicationRecord
    self.table_name = "core_ingestions"
    self.filter_attributes += [:original, :preview, :request_key]

    belongs_to :post, optional: true
    scope :staged, -> { where(post_id: nil) }

    # Run periodically as well as on admission, including during outages.
    def self.prune!
      staged.where("expires_at <= ?", Time.current).delete_all
    end
  end
end
