module Core
  class Identity < ApplicationRecord
    self.table_name = "core_identities"

    def self.user_for(claims)
      identity = find_by(issuer: claims.fetch("iss"), subject: claims.fetch("sub"))
      Core::Account.active_user(identity.user_id) if identity
    end
  end
end
