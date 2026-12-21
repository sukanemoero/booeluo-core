module Core
  # Only the dedicated direct-upload service can publish. Legacy callbacks,
  # URL imports and derivative writers must remain closed even when enabled.
  module IngestionGate
    class Unavailable < StandardError; end

    def self.available?
      ENV["CORE_DIRECT_INGESTION"] == "1" && !CONFIG[:file_hosts] &&
        !CONFIG["use_pretty_image_urls"] && Post.include?(Post::ImageStore::Local2) &&
        IngestionWorkers.configured?
    end

    def self.require_publication!
      raise Unavailable, "safe ingestion unavailable"
    end
  end
end
