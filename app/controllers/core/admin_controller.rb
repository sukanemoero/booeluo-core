module Core
  class AdminController < ActionController::Base
    wrap_parameters false
    protect_from_forgery with: :exception, unless: :bearer_request?
    before_action { response.headers["Cache-Control"] = "no-store" }
    before_action :authenticate_admin!

    rescue_from Oidc::Error, HttpsJson::Error do
      response.headers["WWW-Authenticate"] = "Bearer"
      problem("authentication_required", :unauthorized)
    end
    rescue_from ActionController::InvalidAuthenticityToken do
      problem("invalid_csrf", :forbidden)
    end
    rescue_from ActiveRecord::RecordNotFound do
      problem("not_found", :not_found)
    end
    rescue_from AccountOperator::Invalid, ActionController::ParameterMissing, ActiveRecord::RecordInvalid do
      problem("invalid_request", :unprocessable_entity)
    end
    rescue_from AccountOperator::Conflict, ActiveRecord::RecordNotUnique do
      problem("conflict", :conflict)
    end

    def accounts
      page = Account.where("user_id > ?", after_id).order(:user_id).limit(201).to_a
      rows = page.first(200)
      users = User.where(id: rows.map(&:user_id)).index_by(&:id)
      identities = Identity.where(user_id: rows.map(&:user_id)).includes(:revocation).group_by(&:user_id)
      items = rows.map do |account|
        user = users[account.user_id]
        ids = Array(identities[account.user_id]).map do |ident|
          { id: ident.id, issuer: ident.issuer, subject: ident.subject, revoked: ident.revocation.present? }
        end
        {
          user_id: account.user_id,
          name: user&.name,
          level: user&.level,
          is_admin: user&.is_admin? || false,
          state: account.state,
          identities: ids,
          updated_at: account.updated_at
        }
      end
      render json: { items: items, next: (rows.last.user_id.to_s if page.size > 200) }
    end

    def suspend_account
      require_aal2!
      return if performed?

      user_id = path_id(params[:user_id])
      return problem("self_suspension", :forbidden) if @actor.id == user_id

      account = Account.lock.find(user_id)
      if account.state == "active"
        Account.transaction do
          not_before = [account.tokens_not_before.to_i, Time.current.to_i + 1].max
          account.update!(state: "suspended", tokens_not_before: not_before)
          Session.where(user_id: account.user_id).delete_all
          AuthzOutboxEvent.emit!("account.suspended", user_id: account.user_id)
        end
      end
      render json: { user_id: account.user_id, state: account.state }
    end

    def reactivate_account
      require_aal2!
      return if performed?

      user_id = path_id(params[:user_id])
      account = Account.lock.find(user_id)
      raise AccountOperator::Conflict, "account is not eligible for reactivation" unless %w[active suspended].include?(account.state)

      Account.transaction do
        not_before = [account.tokens_not_before.to_i, Time.current.to_i + 1].max
        account.update!(state: "active", tokens_not_before: not_before)
        Session.where(user_id: account.user_id).delete_all
      end
      render json: { user_id: account.user_id, state: account.state }
    end

    def groups
      page = Group.where("id > ?", after_id).order(:id).limit(201).to_a
      rows = page.first(200)
      memberships = Membership.where(group_id: rows.map(&:id)).group_by(&:group_id)
      users = User.where(id: memberships.values.flatten.map(&:user_id)).index_by(&:id)
      items = rows.map do |group|
        members = Array(memberships[group.id]).map do |m|
          { user_id: m.user_id, name: users[m.user_id]&.name }
        end
        { id: group.id, name: group.name, members: members }
      end
      render json: { items: items, next: (rows.last.id.to_s if page.size > 200) }
    end

    def create_group
      require_aal2!
      return if performed?

      body = json_body(%w[name])
      name = body["name"]
      unless name.is_a?(String) && name.valid_encoding? && name.bytesize.between?(1, 80) &&
          name == name.strip && !name.match?(/[[:cntrl:]]/)
        return problem("invalid_request", :unprocessable_entity)
      end

      group = Group.create!(name: name)
      render json: { id: group.id, name: group.name, members: [] }, status: :created
    end

    def add_group_member
      require_aal2!
      return if performed?

      group = Group.lock.find(path_id(params[:id]))
      body = json_body(%w[user_id])
      user_id = body["user_id"]
      raise AccountOperator::Invalid unless user_id.is_a?(Integer) && user_id > 0

      account = Account.lock.find(user_id)
      raise AccountOperator::Conflict, "account is not active" unless account.state == "active"

      Membership.find_or_create_by!(group_id: group.id, user_id: account.user_id)
      render json: { group_id: group.id, user_id: account.user_id }, status: :created
    end

    def remove_group_member
      require_aal2!
      return if performed?

      group = Group.lock.find(path_id(params[:id]))
      user_id = path_id(params[:user_id])
      Membership.transaction do
        removed = Membership.where(group_id: group.id, user_id: user_id).delete_all
        AuthzOutboxEvent.emit!("group.member_removed", user_id: user_id, group_id: group.id) if removed == 1
      end
      render json: { group_id: group.id, user_id: user_id, removed: true }
    end

    private

    def bearer_request?
      request.authorization.present?
    end

    def authenticate_admin!
      @bearer_claims = nil
      if request.authorization.present?
        raise Oidc::Error unless request.authorization.match?(/\ABearer [^ ]{1,8192}\z/)

        @bearer_claims = Oidc.new.access_token(request.authorization.delete_prefix("Bearer "), scope: "core.accounts.admin")
        @actor = Identity.user_for(@bearer_claims)
      else
        @actor = Session.resolve(session[:core_token])
      end
      return problem("authentication_required", :unauthorized) unless @actor && @actor.is_member_or_higher?
      return problem("forbidden", :forbidden) unless @actor.is_admin?
    end

    def require_aal2!
      return if ENV["CORE_EXECUTION_REQUIRE_AAL2"] == "0"
      return unless @bearer_claims

      problem("step_up_required", :forbidden) unless @bearer_claims["acr"] == "aal2"
    end

    def json_body(allowed)
      raise AccountOperator::Invalid unless request.media_type == "application/json"

      body = request.request_parameters
      raise AccountOperator::Invalid unless (body.keys - allowed).empty?

      body
    end

    def after_id
      params.key?(:after) ? path_id(params[:after]) : 0
    end

    def path_id(value)
      raise ActiveRecord::RecordNotFound unless value.is_a?(String) &&
        value.match?(/\A[1-9][0-9]{0,18}\z/) && value.to_i < 2**63

      value.to_i
    end

    def problem(code, status)
      render json: { error: { code: code } }, status: status
    end
  end
end
