module Core
  # Call only from a protected operator process after reviewing ownership or change evidence.
  class AccountOperator
    class Disabled < StandardError; end
    class Invalid < ArgumentError; end
    class Conflict < Invalid; end

    class Event < ApplicationRecord
      self.table_name = "core_account_events"
    end

    REFERENCE = /\A[A-Za-z0-9][A-Za-z0-9._:-]{0,79}\z/
    NATIVE_ID_LIMIT = 2**31
    GROUP_ID_LIMIT = 2**63

    def initialize(operator_ref:, evidence_ref:)
      unless [operator_ref, evidence_ref].all? { |ref| ref.is_a?(String) && ref.match?(REFERENCE) }
        raise Invalid, "operator and evidence references must be opaque identifiers"
      end

      @operator_ref = operator_ref.dup.freeze
      @evidence_ref = evidence_ref.dup.freeze
    end

    def stage!(user_id:)
      mutate do
        user = User.lock.find(valid_id!(user_id, NATIVE_ID_LIMIT))
        Account.find_by(user_id: user.id) || Account.create!(user_id: user.id).tap do |account|
          audit!("stage", account: account)
        end
      end
    end

    def fail!(user_id:)
      change_account(user_id) do |account|
        next if account.state == "failed"
        raise Conflict, "account is not pending" unless account.state == "pending"

        account.update!(state: "failed")
        audit!("fail", account: account)
      end
    end

    def provision!(name:, issuer:, subject:)
      mutate do
        validate_tuple!(issuer, subject)
        identity = Identity.find_by(issuer: issuer, subject: subject)
        next provisioned_account!(identity, name) if identity

        # Native before_create bootstraps the first user as admin. Use the
        # validated name and explicit member role without that signup callback.
        raise Invalid, "invalid native name" unless name.is_a?(String) && name.valid_encoding?

        user = User.new(name: name, password_hash: "!", level: User.get_user_level(:member))
        unless user.valid?
          # Another operator may have provisioned this tuple while native
          # uniqueness validation was running.
          existing = Identity.uncached { Identity.find_by(issuer: issuer, subject: subject) }
          next provisioned_account!(existing, name) if existing

          raise Invalid, "invalid or unavailable native name"
        end

        id = User.insert_all!([user.attributes.slice("name", "name_normalized", "password_hash", "level")],
          returning: %w[id]).rows.first.first
        User.find(id).set_default_blacklisted_tags
        account = Account.create!(user_id: id, state: "active")
        identity = account.identities.create!(issuer: issuer, subject: subject)
        audit!("provision", account: account, identity: identity)
        account
      end
    rescue ActiveRecord::RecordNotUnique
      mutate { provisioned_account!(Identity.find_by(issuer: issuer, subject: subject), name) }
    end

    def provision_admin!(name:, issuer:, subject:, installation_id:)
      mutate do
        validate_tuple!(issuer, subject)
        unless installation_id.is_a?(String) && installation_id.match?(/\A[A-Za-z0-9][A-Za-z0-9._:-]{0,127}\z/)
          raise Invalid, "invalid installation identifier"
        end
        raise Invalid, "invalid native name" unless name.is_a?(String) && name.valid_encoding?

        bootstrap = BootstrapState.lock.find_by(id: 1)
        if bootstrap&.state == "active"
          if bootstrap.installation_id == installation_id &&
              bootstrap.admin_issuer == issuer && bootstrap.admin_subject == subject
            return Account.find(bootstrap.admin_user_id)
          end
          raise Conflict, "bootstrap admin is already initialized for a different identity"
        end

        identity = Identity.find_by(issuer: issuer, subject: subject)
        if identity
          account = identity.account
          BootstrapState.upsert({
            id: 1, state: "active", installation_id: installation_id,
            admin_user_id: account.user_id, admin_issuer: issuer,
            admin_subject: subject, evidence_ref: @evidence_ref,
            updated_at: Time.current
          }, unique_by: :id)
          return account
        end

        user = User.new(name: name, password_hash: "!", level: User.get_user_level(:admin))
        raise Invalid, "invalid or unavailable native name" unless user.valid?

        id = User.insert_all!([user.attributes.slice("name", "name_normalized", "password_hash", "level")],
          returning: %w[id]).rows.first.first
        User.find(id).set_default_blacklisted_tags
        account = Account.create!(user_id: id, state: "active")
        identity = account.identities.create!(issuer: issuer, subject: subject)
        audit!("provision", account: account, identity: identity)
        BootstrapState.upsert({
          id: 1, state: "active", installation_id: installation_id,
          admin_user_id: account.user_id, admin_issuer: issuer,
          admin_subject: subject, evidence_ref: @evidence_ref,
          updated_at: Time.current
        }, unique_by: :id)
        account
      end
    end

    def link!(user_id:, issuer:, subject:)
      mutate do
        validate_tuple!(issuer, subject)
        user = User.lock.find(valid_id!(user_id, NATIVE_ID_LIMIT))
        account = Account.lock.find_or_create_by!(user_id: user.id)
        raise Conflict, "account is suspended" if account.state == "suspended"

        identity = account.identities.find_by(issuer: issuer)
        if identity
          unless identity.subject == subject && !identity.revocation
            raise Conflict, "a different or revoked identity is already recorded"
          end
        else
          identity = account.identities.create!(issuer: issuer, subject: subject)
          audit!("link", account: account, identity: identity)
        end
        account.update!(state: "active") unless account.state == "active"
        account
      end
    rescue ActiveRecord::RecordNotUnique
      raise Conflict, "identity already belongs to another account"
    end

    def suspend!(user_id:)
      change_account(user_id) do |account|
        next if account.state == "suspended"
        raise Conflict, "account is not active" unless account.state == "active"

        revoke_sessions!(account, state: "suspended")
        AuthzOutboxEvent.emit!("account.suspended", user_id: account.user_id)
        audit!("suspend", account: account)
      end
    end

    def unlink!(user_id:, issuer:, subject:)
      change_identity(user_id, issuer, subject) do |account, identity|
        next if identity.revocation

        Identity::Revocation.create!(identity_id: identity.id)
        state = account.identities.linked.exists? ? account.state : "suspended"
        revoke_sessions!(account, state: state)
        AuthzOutboxEvent.emit!("identity.unlinked", user_id: account.user_id)
        audit!("unlink", account: account, identity: identity)
      end
    end

    def reactivate!(user_id:, issuer:, subject:)
      change_identity(user_id, issuer, subject) do |account, identity|
        revocation = identity.revocation
        next if account.state == "active" && !revocation
        unless %w[active suspended].include?(account.state)
          raise Conflict, "account is not eligible for reactivation"
        end

        revocation&.destroy!
        revoke_sessions!(account, state: "active")
        audit!("reactivate", account: account, identity: identity)
      end
    end

    def create_group!(name:)
      mutate do
        unless name.is_a?(String) && name.valid_encoding? && name.bytesize.between?(1, 80) &&
            name == name.strip && !name.match?(/[[:cntrl:]]/)
          raise Invalid, "invalid group name"
        end

        group = Group.find_by(name: name) || Group.create_or_find_by!(name: name)
        audit!("group_create", group: group) if group.previously_new_record?
        group
      end
    end

    def add_member!(group_id:, user_id:)
      change_membership(group_id, user_id) do |group, account|
        next if group.memberships.exists?(user_id: account.user_id)
        raise Conflict, "account is not active" unless account.state == "active"

        group.memberships.create!(account: account)
        audit!("member_add", account: account, group: group)
      end
    end

    def remove_member!(group_id:, user_id:)
      change_membership(group_id, user_id) do |group, account|
        removed = group.memberships.where(user_id: account.user_id).delete_all
        if removed == 1
          AuthzOutboxEvent.emit!("group.member_removed", user_id: account.user_id, group_id: group.id)
          audit!("member_remove", account: account, group: group)
        end
      end
    end

    private

    def mutate
      Account.transaction(requires_new: true) do
        unless ENV["CORE_ACCOUNT_OPERATOR"] == "enabled" &&
            ENV["CORE_ACCOUNT_OPERATOR_ROLE"].present? &&
            Account.with_connection { |db| db.select_value("SELECT current_user") } == ENV["CORE_ACCOUNT_OPERATOR_ROLE"] &&
            Account.with_connection { |db| db.select_value("SELECT has_table_privilege('core_account_events', 'INSERT')") }
          raise Disabled, "protected account operator process required"
        end

        yield
      end
    end

    def audit!(action, account: nil, identity: nil, group: nil)
      Event.create!(action: action, user_id: account&.user_id, identity_id: identity&.id, group_id: group&.id,
        operator_ref: @operator_ref, evidence_ref: @evidence_ref)
    end

    def provisioned_account!(identity, name)
      if identity && Event.exists?(action: "provision", identity_id: identity.id,
          operator_ref: @operator_ref, evidence_ref: @evidence_ref) && identity.account.user.name == name
        return identity.account
      end

      raise Conflict, "identity or native name is already in use"
    end

    def change_account(user_id)
      mutate do
        account = Account.lock.find(valid_id!(user_id, NATIVE_ID_LIMIT))
        yield account
        account
      end
    end

    def change_identity(user_id, issuer, subject)
      change_account(user_id) do |account|
        validate_tuple!(issuer, subject)
        yield account, account.identities.find_by!(issuer: issuer, subject: subject)
      end
    end

    def change_membership(group_id, user_id)
      mutate do
        group = Group.lock.find(valid_id!(group_id, GROUP_ID_LIMIT))
        account = Account.lock.find(valid_id!(user_id, NATIVE_ID_LIMIT))
        yield group, account
        group
      end
    end

    def revoke_sessions!(account, state:)
      # Whole-second JWT timestamps cannot distinguish assertions issued in
      # the same second as a revocation. Require a later assertion.
      not_before = [account.tokens_not_before.to_i, Time.current.to_i + 1].max
      account.update!(state: state, tokens_not_before: not_before)
      Session.where(user_id: account.user_id).delete_all
    end

    def valid_id!(id, limit)
      raise Invalid, "invalid record identifier" unless id.is_a?(Integer) && (1...limit).cover?(id)

      id
    end

    def validate_tuple!(issuer, subject)
      unless issuer.is_a?(String) && issuer.ascii_only? && issuer.bytesize.between?(1, 512) &&
          subject.is_a?(String) && subject.ascii_only? && subject.match?(/\A[\x20-\x7e]{1,255}\z/) &&
          !subject.blank?
        raise Invalid, "invalid issuer or subject"
      end

      HttpsJson.url(issuer)
    rescue HttpsJson::Error
      raise Invalid, "invalid issuer or subject"
    end
  end
end
