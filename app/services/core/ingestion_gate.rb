module Core
  # The existing native publishers modify originals and decode in the Rails
  # trust domain. They cannot consume a scanner verdict safely yet.
  module IngestionGate
    class Unavailable < StandardError; end

    def self.available?
      false
    end

    def self.require_publication!
      raise Unavailable, "safe ingestion unavailable"
    end
  end
end
