module Core
  class ManagementController < ApplicationController
    layout "default"
    before_action :private_response, :require_member
    before_action :require_admin, only: [:accounts, :groups]

    rescue_from ActiveRecord::RecordNotFound do
      head :not_found
    end
    rescue_from Registry::Invalid, JSON::ParserError, ActionController::ParameterMissing,
      ActiveRecord::RecordInvalid, ActiveRecord::RecordNotUnique do
      render plain: "The resource or configuration is invalid. Review the form and try again.",
        status: :unprocessable_entity
    end
    rescue_from Registry::Stale do
      render plain: "The resource changed. Return to the resource page and reload before retrying.",
        status: :conflict
    end

    def index
      @kind = params[:kind].presence
      raise Registry::Invalid if @kind && !Resource::KINDS.include?(@kind)

      resources = accessible("view")
      resources = resources.where(kind: @kind) if @kind
      @resources, @next = paginate(resources)
      @ingestion = IngestionGate.available?
      @authentication = Oidc.configured?
    end

    def show
      @resource = accessible("view").find(params[:id])
      @editable = accessible("edit").exists?(@resource.id)
      @revisions, @next = paginate(Revision.where(resource_id: @resource.id))
      @manageable = accessible("manage").exists?(@resource.id)
      if @manageable
        @events = AuditEvent.where(resource_id: @resource.id).order(id: :desc).limit(25)
        @grants = Grant.where(resource_id: @resource.id).order(:id).limit(50)
      end
    end

    def new
    end

    def create
      resource, = registry.create!(name: params.require(:name), kind: params.require(:kind), **revision_fields)
      redirect_to core_manage_resource_path(resource.id), status: :see_other
    end

    def revise
      resource, = registry.revise!(params[:id], generation: integer(params.require(:generation)), **revision_fields)
      redirect_to core_manage_resource_path(resource.id), status: :see_other
    end

    def activate
      resource = registry.activate!(params[:id], generation: integer(params.require(:generation)),
        revision_id: integer(params.require(:revision_id)))
      redirect_to core_manage_resource_path(resource.id), status: :see_other
    end

    def ingestions
      @ingestion = IngestionGate.available?
      @uploads = Ingestion.where(user_id: @current_user.id)
        .select(:id, :created_at, :expires_at, :post_id, :file_ext, :byte_count)
        .order(created_at: :desc).limit(30)
      @failures = IngestionFailure.where(user_id: @current_user.id).order(bucket: :desc, id: :desc).limit(30)
    end

    def accounts
      @accounts, @next = paginate(Account.includes(:user), key: :user_id)
      @identities = Identity.where(user_id: @accounts.map(&:user_id)).group(:user_id).count
    end

    def groups
      @groups, @next = paginate(Group.all)
      if params[:group_id].present?
        @group = Group.find(integer(params[:group_id]))
        @group_users, @member_next = paginate(
          User.where(id: Membership.where(group_id: @group.id).select(:user_id)), cursor: params[:member_after]
        )
      end
    end

    private

    def require_member
      if @current_user.is_anonymous?
        redirect_to user_login_path
      elsif !@current_user.is_member_or_higher?
        head :forbidden
      end
    end

    def require_admin
      head :forbidden unless @current_user.is_admin_or_higher?
    end

    def paginate(rows, key: :id, cursor: params[:after])
      limit = 30
      table = rows.arel_table
      records = rows.where(table[key].gt(integer(cursor || "0"))).order(table[key].asc).limit(limit + 1).to_a
      next_id = records.fetch(limit - 1).public_send(key) if records.length > limit
      [records.first(limit), next_id]
    end

    def accessible(verb)
      Resource.permitted(@current_user, verb, authenticated: authenticated_scope)
    end

    def registry
      Registry.new(@current_user, authenticated: authenticated_scope)
    end

    def authenticated_scope
      Session.for_token(session[:core_token])
        .where("expires_at > statement_timestamp() AND idle_until > statement_timestamp()")
    end

    def revision_fields
      raw = params.require(:configuration)
      raise Registry::Invalid unless raw.is_a?(String) && raw.bytesize <= 32.kilobytes

      input = JSON.parse(raw, max_nesting: 12)
      raise Registry::Invalid unless input.is_a?(Hash) && (input.keys - %w[settings dependency_id bindings]).empty?

      { settings: input["settings"], dependency_id: input["dependency_id"], bindings: input.fetch("bindings", []) }
    end

    def integer(value)
      unless value.is_a?(String) && value.match?(/\A[0-9]{1,19}\z/) && value.to_i < 2**63
        raise Registry::Invalid
      end
      value.to_i
    end

    def private_response
      response.headers["Cache-Control"] = "no-store"
    end
  end
end
