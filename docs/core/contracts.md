# Core Integration Contracts

The [OpenAPI specification](openapi.yml) defines the versioned HTTP API.
The native management UI uses the same account and resource policies.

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
