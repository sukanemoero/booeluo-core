module Core
  class Preference < ApplicationRecord
    self.table_name = "core_preferences"
    self.primary_key = "user_id"

    CHOICES = {
      "theme" => %w[system light dark],
      "density" => %w[normal compact technical],
      "rating_display" => %w[show conceal_high conceal_unrated]
    }.freeze
    FIELDS = (CHOICES.keys + %w[display_name avatar_post_id]).freeze

    def apply!(actor, changes)
      raise Registry::Invalid unless changes.is_a?(Hash) && changes.any? && (changes.keys - FIELDS).empty?
      CHOICES.each do |field, choices|
        raise Registry::Invalid if changes.key?(field) && !choices.include?(changes[field])
      end
      name = changes["display_name"]
      unless name.nil? || (name.is_a?(String) && name.present? && name.length <= 64 && !name.match?(/[[:cntrl:]]/))
        raise Registry::Invalid
      end
      avatar = changes["avatar_post_id"]
      unless avatar.nil? || (avatar.is_a?(Integer) && avatar.between?(1, 2**31 - 1))
        raise Registry::Invalid
      end
      assign_attributes(changes)
      if avatar_post_id && !safe_avatar?(actor, lock: true)
        raise ActiveRecord::RecordNotFound if changes.key?("avatar_post_id")
        self.avatar_post_id = nil
      end
      raise Registry::Stale if generation >= 2**53 - 1
      self.generation += 1
      save!
    end

    def payload(actor)
      result = attributes.slice("generation", *FIELDS)
      result["avatar_post_id"] = nil if avatar_post_id && !safe_avatar?(actor)
      result
    end

    private

    def safe_avatar?(actor, lock: false)
      # Only a completed, scanner/decoder-verified publication. Never load image bytes.
      verified = Ingestion.where.not(verified_at: nil).where(rating: "s").select(:post_id)
      post = Post.where(status: "active", rating: "s", id: verified).lock(lock).find_by(id: avatar_post_id)
      post && !post.is_held? && post.can_be_seen_by?(actor)
    end
  end
end
