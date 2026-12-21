module Core
  class RegistryController < ActionController::Base
    wrap_parameters false
    protect_from_forgery with: :exception
    before_action :private_response
    before_action :authenticate, except: [:capabilities, :readiness]
    rescue_from Oidc::Error, HttpsJson::Error, with: :unauthorized
    rescue_from ActiveRecord::RecordNotFound do
      problem("not_found", :not_found)
    end
    rescue_from Registry::Invalid, ActionController::ParameterMissing, ActiveRecord::RecordInvalid do
      problem("invalid_request", :unprocessable_entity)
    end
    rescue_from Registry::Stale, ActiveRecord::RecordNotUnique do
      problem("conflict", :conflict)
    end
    rescue_from ActionController::InvalidAuthenticityToken do
      problem("invalid_csrf", :forbidden)
    end

    def capabilities
      render json: { version: "1", authentication_configured: Oidc.configured?,
        resource_registry: true, service_delegation: false, ingestion: IngestionGate.available? }
    end

    def readiness
      database = ApplicationRecord.with_connection do |connection|
        connection.select_value("SELECT to_regclass('core_resources') IS NOT NULL")
      end
      render json: { registry: database, ingestion: false },
        status: database ? :ok : :service_unavailable
    rescue ActiveRecord::ConnectionNotEstablished, ActiveRecord::StatementInvalid
      problem("database_unavailable", :service_unavailable)
    end

    def index
      cursor = params.fetch(:after, "0")
      unless cursor.is_a?(String) && cursor.match?(/\A[0-9]{1,19}\z/) && cursor.to_i < 2**63
        return problem("invalid_cursor", :unprocessable_entity)
      end

      rows = Resource.permitted(@actor, "view").where("id > ?", cursor.to_i).order(:id).limit(51).to_a
      more = rows.length > 50
      rows = rows.first(50)
      render json: { items: rows.map { |resource| summary(resource) }, next: (rows.last.id.to_s if more) }
    end

    def show
      resource = Resource.permitted(@actor, "view").find(params[:id])
      render json: summary(resource)
    end

    def resolve
      resource = Resource.permitted(@actor, "use").find(params[:id])
      revision = resource.active_revision
      raise ActiveRecord::RecordNotFound unless revision

      Registry.new(@actor).authorize_use!(revision)
      render json: { resource_id: resource.id, revision_id: revision.id, kind: resource.kind }
    end

    def create
      body = body_params(%w[kind name settings dependency_id bindings])
      resource, revision = Registry.new(@actor).create!(name: body["name"], kind: body["kind"],
        **revision_args(body))
      render json: summary(resource).merge(draft_revision_id: revision.id), status: :created
    end

    def revise
      body = body_params(%w[generation settings dependency_id bindings])
      resource, revision = Registry.new(@actor).revise!(params[:id], generation: body["generation"],
        **revision_args(body))
      render json: summary(resource).merge(draft_revision_id: revision.id), status: :created
    end

    def activate
      body = body_params(%w[generation revision_id])
      resource = Registry.new(@actor).activate!(params[:id], generation: body["generation"],
        revision_id: body["revision_id"])
      render json: summary(resource)
    end

    private

    def authenticate
      authorization = request.authorization
      @actor = if authorization.present?
        # Browser sessions are required for writes; delegated machine writes are
        # unavailable until Security and Backend agree on the delegation contract.
        return unauthorized unless request.get? && authorization.match?(/\ABearer [^ ]{1,8192}\z/)

        scope = action_name == "resolve" ? "core.registry.use" : "core.registry.read"
        claims = Oidc.new.access_token(authorization.delete_prefix("Bearer "), scope: scope)
        Identity.user_for(claims)
      else
        Session.resolve(session[:core_token])
      end
      unauthorized unless @actor && @actor.is_member_or_higher?
    end

    def body_params(allowed)
      raise Registry::Invalid unless request.media_type == "application/json"

      body = request.request_parameters
      raise Registry::Invalid unless (body.keys - allowed).empty?

      body
    end

    def revision_args(body)
      { settings: body["settings"], dependency_id: body["dependency_id"], bindings: body.fetch("bindings", []) }
    end

    def summary(resource)
      resource.as_json(only: [:id, :kind, :name, :generation, :active_revision_id])
    end

    def private_response
      response.headers["Cache-Control"] = "no-store"
    end

    def unauthorized
      response.headers["WWW-Authenticate"] = "Bearer"
      problem("authentication_required", :unauthorized)
    end

    def problem(code, status)
      render json: { error: { code: code } }, status: status
    end
  end
end
