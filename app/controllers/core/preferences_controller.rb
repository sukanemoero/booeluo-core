module Core
  class PreferencesController < PersonalController
    def build_info
      render json: { component: "core", version: nil, commit: nil, channel: nil, built_at: nil }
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
