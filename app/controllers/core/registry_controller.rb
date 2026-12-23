module Core
  class RegistryController < ActionController::Base
    class InvalidCursor < StandardError; end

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
    rescue_from InvalidCursor do
      problem("invalid_cursor", :unprocessable_entity)
    end
    rescue_from Registry::Stale, ActiveRecord::RecordNotUnique do
      problem("conflict", :conflict)
    end
    rescue_from ActiveRecord::Deadlocked, ActiveRecord::SerializationFailure do
      problem("conflict", :conflict)
    end
    rescue_from ActionController::InvalidAuthenticityToken do
      problem("invalid_csrf", :forbidden)
    end

    def capabilities
      render json: { version: "1", authentication_configured: Oidc.configured?,
        resource_registry: true, registry_snapshots: true, service_delegation: ExecutionGrant.configured?,
        ingestion: IngestionGate.available? }
    end

    def readiness
      database = ApplicationRecord.with_connection do |connection|
        connection.select_value(<<~SQL)
          SELECT to_regclass('core_resources') IS NOT NULL
            AND to_regclass('core_registry_import_revisions') IS NOT NULL
            AND to_regclass('core_identity_revocations') IS NOT NULL
        SQL
      end
      ingestion_ready = IngestionGate.available? && IngestionWorkers.ready?
      render json: { registry: database, ingestion: ingestion_ready },
        status: database ? :ok : :service_unavailable
    rescue ActiveRecord::ConnectionNotEstablished, ActiveRecord::StatementInvalid
      problem("database_unavailable", :service_unavailable)
    end

    def index
      kind = params[:kind]
      query = params[:q]
      state = params[:state]
      raise Registry::Invalid if kind && !Resource::KINDS.include?(kind)
      raise Registry::Invalid if query && !(query.is_a?(String) && query.length.between?(1, 120) && !query.match?(/[[:cntrl:]]/))

      rows = viewable(include_archived: state == "archived")
      rows = rows.where(kind: kind) if kind
      rows = rows.where("name ILIKE ?", "%#{Resource.sanitize_sql_like(query)}%") if query
      rows = case state
      when nil then rows
      when "draft" then rows.where(active_revision_id: nil)
      when "active" then rows.where.not(active_revision_id: nil)
      when "archived" then rows.where.not(archived_at: nil)
      else raise Registry::Invalid
      end
      render json: page(rows) { |resource| summary(resource) }
    end

    def show
      resource = viewable(include_archived: true).find(resource_id)
      render json: summary(resource)
    end

    def history
      resources = viewable(include_archived: true).where(id: resource_id)
      rows = Revision.find_by_sql(<<~SQL)
        SELECT revision.id, revision.resource_id, revision.kind, revision.created_at
        FROM (#{resources.select(:id).to_sql}) allowed
        LEFT JOIN LATERAL (
          SELECT id, resource_id, kind, created_at FROM core_revisions
          WHERE resource_id = allowed.id AND id > #{cursor_id}
          ORDER BY id LIMIT 51
        ) revision ON TRUE
        ORDER BY revision.id
      SQL
      raise ActiveRecord::RecordNotFound if rows.empty?

      result = page_items(rows.select(&:id)) do |revision|
        revision.as_json(only: [:id, :resource_id, :kind, :created_at])
      end
      render json: result
    end

    def revision
      graph = resolver.revision!(resource_id, path_id(params[:revision_id]))
      render json: Snapshot.revision_payload(graph.first, endpoint: true)
    end

    def dependencies
      graph = if params.key?(:revision_id)
        resolver.revision!(resource_id, path_id(params[:revision_id]))
      else
        resolver.active!(resource_id, permission: "view")
      end
      render json: Snapshot.payload(graph, endpoint: true)
    end

    def snapshot
      render json: Snapshot.payload(resolver.active!(resource_id), endpoint: false)
    end

    def resolve
      revision = resolver.active!(resource_id).first
      render json: { resource_id: revision.resource_id, revision_id: revision.id, kind: revision.kind }
    end

    def create
      body = body_params(%w[kind name settings dependency_id bindings])
      resource, revision = registry.create!(name: body["name"], kind: body["kind"],
        **revision_args(body))
      render json: summary(resource).merge(draft_revision_id: revision.id), status: :created
    end

    def revise
      body = body_params(%w[generation settings dependency_id bindings])
      resource, revision = registry.revise!(resource_id, generation: body["generation"],
        **revision_args(body))
      render json: summary(resource).merge(draft_revision_id: revision.id), status: :created
    end

    def activate
      body = body_params(%w[generation revision_id])
      resource = registry.activate!(resource_id, generation: body["generation"],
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

        scope = %w[resolve snapshot].include?(action_name) ? "core.registry.use" : "core.registry.read"
        claims = Oidc.new.access_token(authorization.delete_prefix("Bearer "), scope: scope)
        @authenticated = Identity.verified(claims)
        Identity.user_for(claims)
      else
        token = session[:core_token]
        @authenticated = Session.for_token(token)
          .where("expires_at > statement_timestamp() AT TIME ZONE 'UTC' AND idle_until > statement_timestamp() AT TIME ZONE 'UTC'")
        Session.resolve(token)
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
      resource.as_json(only: [:id, :kind, :name, :generation, :active_revision_id, :archived_at])
    end

    def viewable(include_archived: false)
      Resource.permitted(@actor, "view", include_archived: include_archived, authenticated: @authenticated)
    end

    def resolver
      Snapshot.new(@actor, authenticated: @authenticated)
    end

    def registry
      Registry.new(@actor, authenticated: @authenticated)
    end

    def resource_id
      path_id(params[:id])
    end

    def path_id(value)
      raise ActiveRecord::RecordNotFound unless value.is_a?(String) &&
        value.match?(/\A[1-9][0-9]{0,18}\z/) && value.to_i < 2**63

      value.to_i
    end

    def page(rows)
      rows = rows.where(rows.arel_table[:id].gt(cursor_id)).order(:id).limit(51).to_a
      page_items(rows) { |item| yield item }
    end

    def cursor_id
      cursor = params.fetch(:after, "0")
      unless cursor.is_a?(String) && cursor.match?(/\A[0-9]{1,19}\z/) && cursor.to_i < 2**63
        raise InvalidCursor
      end

      cursor.to_i
    end

    def page_items(rows)
      items = rows.first(50)
      { items: items.map { |item| yield item }, next: (items.last.id.to_s if rows.length > 50) }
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
