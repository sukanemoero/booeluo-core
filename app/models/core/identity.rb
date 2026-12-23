module Core
  class Identity < ApplicationRecord
    self.table_name = "core_identities"

    class Revocation < ApplicationRecord
      self.table_name = "core_identity_revocations"
    end

    belongs_to :account, foreign_key: :user_id
    has_one :revocation, class_name: "Core::Identity::Revocation", foreign_key: :identity_id

    scope :linked, -> { where.missing(:revocation) }

    def self.verified(claims)
      issued_at = claims["iat"]
      return none unless issued_at.is_a?(Integer) && (0...2**63).cover?(issued_at)

      linked.where(issuer: claims.fetch("iss"), subject: claims.fetch("sub"))
        .joins(:account).merge(Account.active)
        .where("core_accounts.tokens_not_before IS NULL OR core_accounts.tokens_not_before <= ?", issued_at)
    end

    def self.user_for(claims)
      User.where(id: verified(claims).select(:user_id)).take
    end
  end
end
