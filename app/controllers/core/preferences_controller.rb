module Core
  class PreferencesController < PersonalController
    def self.build_commit(path = Rails.root.join("config/build-commit"))
      value = File.binread(path, 65)
      value if value&.match?(/\A(?:[0-9a-f]{40}|[0-9a-f]{64})\z/)
    rescue SystemCallError
      nil
    end

    def build_info
      response.headers["Cache-Control"] = "no-store"
      render json: { component: "core", version: nil, commit: self.class.build_commit, channel: nil, built_at: nil }
    end

    def show
      raise Registry::Invalid unless request.query_parameters.empty?
      render json: preference.payload(@actor)
    end

    def update
      result = mutate(%w[generation changes]) do |body|
        record = preference
        check_generation!(record, body["generation"])
        record.apply!(@actor, body["changes"])
        record.payload(@actor)
      end
      render json: result
    end

    private

    def preference
      Preference.find_or_initialize_by(user_id: @actor.id)
    end
  end
end
