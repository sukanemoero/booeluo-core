# Core Integration Contracts

The [OpenAPI specification](openapi.yml) defines the versioned HTTP API.
The native management UI uses the same account and resource policies.

## Integrated Application Plane Additions

- `GET /core/v1/capabilities` advertises `registry_bearer_writes`, `registry_acl_api`, `library_api`, and `execution_authz_check`.
- Registry write endpoints (`POST /core/v1/resources`, `PATCH /core/v1/resources/:id`, `POST /core/v1/resources/:id/revisions`, `POST /core/v1/resources/:id/activation`, `POST /core/v1/resources/:id/archive`, `PATCH /core/v1/resources/:id/permissions`) accept scoped Bearer tokens (`core.registry.write`) in addition to browser session + CSRF. `PATCH /core/v1/resources/:id` performs a generation-checked display-name rename (`{ generation, name }`, requires `edit`, records a `rename` audit event with `revision_id: nil`) without mutating revisions, ownership, credential references, or grants. `PATCH .../permissions` requires `aal2` when `CORE_EXECUTION_REQUIRE_AAL2 != "0"`.
- `GET /core/v1/resources/:id/revisions/:revision_id?view=editor` returns the non-secret editable projection (including endpoint/credential/TLS references) only for principals with `edit` or `manage`.
- Online ACL & directory endpoints: `GET /core/v1/resources/:id/permissions` (`manage`), `GET /core/v1/resources/:id/effective-permissions` (`view` for self, `manage` for another user), `PATCH /core/v1/resources/:id/permissions` (`share` + each exact permission), and `GET /core/v1/principals`.
- Authorization outbox & live revocation check: `core_authz_outbox` records grant, revoke, archive, suspension, unlink, and group-removal events in the same transaction. `POST /core/v1/execution-authorization/check` checks effective `use` on historic pinned revisions without requiring `active_revision_id == revision_id`. `GET /core/v1/authz-events` streams outbox events to authorized workload peers.
- Core library APIs: `GET /core/v1/me`, `GET /core/v1/posts`, `GET /core/v1/posts/:post_id`, `GET /core/v1/posts/:post_id/preview`, `GET /core/v1/tags`, `GET /core/v1/ingestions`, `GET /core/v1/ingestions/:id`.
- Admin account/group APIs (`core.accounts.admin` + native admin + `aal2` on mutations): `GET /core/v1/admin/accounts`, `POST /core/v1/admin/accounts/:user_id/{suspend,reactivate}`, `GET/POST /core/v1/admin/groups`, `POST /core/v1/admin/groups/:id/members`, `DELETE /core/v1/admin/groups/:id/members/:user_id`.
- First-run admin bootstrap: `Core::AccountOperator#provision_admin!` (`rake core:account:provision_admin`) records singleton `core_bootstrap_state` and refuses to silently bind a different identity.

## Security and Accounts

Register the exact HTTPS callback `/core/auth/callback` for a public OIDC client.
Core uses authorization code with PKCE S256 and query responses. The provider
must return the RFC 9207 `iss` parameter. Pin the issuer, authorization endpoint,
token endpoint, and JWKS endpoint in the
[environment configuration](../../deploy/core/core.env.example).

Core checks issuer, audience, signature, expiry, and nonce. It consumes callback
state once in PostgreSQL before exchanging the code. Browser sessions expire
after two hours or 15 minutes of inactivity. Writes require CSRF protection.
Logout revokes the current session; local suspension blocks new authorization.
Security back-channel logout, external revocation, and step-up are not wired.

API clients use RFC 9068 RS256 access tokens with `jti`, an API-specific audience,
a permitted client ID, and the required scope. Access-token lifetime is capped
at ten minutes. Core caches JWKS for up to 60 seconds, with bounded refresh on
key changes. ID tokens and transport certificates do not authorize API requests.

An operator must verify ownership before linking an identity to a native user.
Unlinking reserves the issuer and subject pair, revokes local sessions, and
sets a token cutoff. Reactivation requires the same verified identity. Legacy
passwords, password hashes, API keys, and session cookies cannot sign in.
Dormant credential columns remain in the database and must not be exported.

## Registry and Backend

The registry describes HTTPS providers, model capabilities, profile bindings,
and execution policies. It does not probe providers or execute jobs. Registry
reads require the relevant `view` or `use` grant across pinned dependencies,
including optional bindings. `core.registry.read` covers metadata reads;
`core.registry.use` covers resolution and ordinary snapshots. Ordinary use
snapshots omit provider endpoints and credential or TLS policy references.
Dependency-aware view responses can include endpoints.

`POST /core/v1/execution-snapshot` requires a configured, distinct execution
audience and an allowlisted client. Security must issue a grant with scope
`core.registry.execute`, a lifetime of at most 60 seconds, a unique `jti`, and
signed `core_job_id`, `core_resource_id`, and `core_revision_id` claims. The
subject must retain local access to the exact active Strategy revision and its
dependencies.

A grant can be redeemed once. A replay returns `409`; reconcile the job before
requesting a new grant. The response identifies the immutable snapshot by
SHA-256 and includes opaque credential references for Security to resolve.
Settings are applied in this order: connection transport, model defaults,
profile overrides, binding overrides. A returned snapshot cannot be retracted
by later revocation.

Operator transfers preserve source resource and revision IDs in a mapping
ledger. Conflicting retries are rejected. Exports omit credential and TLS
policy references; review and restore those settings before activation.

## Direct Upload

`POST /post/create.json` accepts one JPEG, PNG, GIF, or WebP image. The entire
multipart request is limited to 1 MiB. Staging allows four pending uploads per
account and 64 overall; entries expire after ten minutes.

Core hashes the staged bytes, checks the scanner and decoder verdicts against
the original, and rechecks authorization before committing the post, original,
and preview atomically. Retry an uncertain result with the same
`Idempotency-Key`; conflicting requests or duplicate originals return `409`.
Backend scan attestations are not accepted.
