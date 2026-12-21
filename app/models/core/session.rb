module Core
  class Session < ApplicationRecord
    self.table_name = "core_sessions"
    IDLE = 15.minutes
    LIFETIME = 2.hours

    def self.issue!(user)
      account = Core::Account.find(user.id)
      account.with_lock do
        raise ActiveRecord::RecordNotFound unless account.state == "active"

        token = SecureRandom.urlsafe_base64(32)
        now = Time.current
        create!(user_id: user.id, token_digest: Digest::SHA256.hexdigest(token),
          expires_at: now + LIFETIME, idle_until: now + IDLE)
        token
      end
    end

    def self.for_token(token)
      return none unless token.is_a?(String) && token.match?(/\A[A-Za-z0-9_-]{43}\z/)

      where(token_digest: Digest::SHA256.hexdigest(token))
    end

    def self.resolve(token)
      now = Time.current
      record = for_token(token).where("expires_at > ? AND idle_until > ?", now, now).take
      return unless record

      user = Core::Account.active_user(record.user_id)
      return unless user

      touched = where(id: record.id).where("expires_at > ? AND idle_until > ?", now, now)
        .update_all(["idle_until = GREATEST(idle_until, LEAST(expires_at, ?))", now + IDLE])
      user if touched == 1
    end
  end
end
