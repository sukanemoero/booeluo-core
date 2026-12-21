# Core R3 contracts

## Security and account migration

Security owns credentials, account authentication, MFA, signing keys and PKI.
Core owns native attribution and business authorization. Register the exact
HTTPS callback `/core/auth/callback` and a public OIDC client using code + S256
and `response_mode=query`. The provider must return the RFC 9207 `iss` field.
Pin the issuer, authorization/token/JWKS endpoints and the browser client ID
through deployment config. Core verifies the exact issuer/single audience,
RS256, nonce, state, expiration, issuance time and signing key. It never
retrieves key URLs from tokens. Configure the independent JWT API audience,
allowed OAuth client IDs and short-lived RFC 9068 `at+jwt` tokens. A bearer
token can read registry metadata or resolve authorized references; an ID
token, mesh certificate, cookie hint, or legacy hash is not an API credential.

For each existing account, export only native ID and approved non-credential
metadata to a reviewed ownership-verification workflow. Security must supply
verified issuer/subject ownership evidence out of band. Use the Core account
operator only after reviewing both that evidence and the intended native ID.
Preserve the pending/failed states until the review is complete. The link is immutable, collisions roll back and
succeeding retries with the same tuple are idempotent. No username/email
matching, automatic JIT linking, reusable hash export, or registration of a
credential in Core. The protected core:account:suspend task revokes local sessions
and future local token authorization. Restricted operator access to these
methods must be separate from the online Rails database role. Production
approval, evidence retention and Security integration remain release gates.

Account and group operations run in a restricted operator process:
core:account:{stage,fail,link,provision,suspend,unlink,reactivate} and
core:group:{create,add_member,remove_member}. Set CORE_ACCOUNT_OPERATOR=enabled,
the effective CORE_ACCOUNT_OPERATOR_ROLE, and opaque CORE_ACCOUNT_OPERATOR_REF
and CORE_ACCOUNT_EVIDENCE_REF values. The database role must be allowed to
insert account audit events. Only a reviewed Security ownership proof permits
linking an existing native ID; provisioning requires separately verified
identity and creates a non-privileged member without a usable native credential.
Unlink reserves the tuple, invalidates local sessions and sets a token cutoff;
reactivation only permits the same verified tuple. Existing credentials are
not copied. The web management pages are read-only for accounts and groups
until Security supplies online fresh-authentication and revocation semantics.

Run core:session:prune periodically from a protected maintenance runner.
OIDC authorization flows are consumed once in PostgreSQL before token exchange;
bounded JWKS refresh permits rotation without accepting unverified tokens.
The API requires RFC 9068 token type and jti. External Security revocation
and end-session are separate integration gates.

Core sessions last up to 2 hours with 15 minutes idle expiry; locally stored
sessions are rechecked on every protected request. Logout revokes the current
Core session; global Security logout/back-channel revocation is not wired.
Access tokens have a 10-minute maximum lifetime and JWKS is cached at most
60 seconds (unknown key fails closed). No new login without Security. Local
suspension is immediate on the next request. Other Security revocations do not
propagate until expiry or explicit Core suspension. Do not enable high-risk
online account/ACL operations until Security supplies a fresh-authentication and
revocation contract. Core does not interpret MFA from arbitrary claims.

Legacy password login/check, signup, email changes/activation, reset and API
key HTTP actions are retired. State-changing native post and account endpoints
covered here require POST; native post updates require a member for PUT as well
as POST. Old session cookies and password/API parameters do not sign in. Native metadata, attribution and authorization checks remain.
The legacy password_hash and api_key columns are dormant and preserved for the
approved migration/rollback process. Never expose them via exports or backups
shared with other services.

## Registry, Frontend and Backend

[OpenAPI](openapi.yml) is the versioned HTTP contract. Frontend may use its BFF
for tokens; browser writes on Core require a Core session and CSRF proof.
Capabilities are flags; readiness is separate. No default admin bypass.
Owners have all verbs on their own resource, subject to native member level
and active Core account. Other users need exact user/group grants. A grant
does not imply other verbs; share cannot confer permissions the actor lacks.
Archive preserves history. Use and activation check each pinned dependency
including connection revisions reached via model and profile revisions.
IDs are opaque. Resolution retains the IDs-only response. The versioned
snapshot additionally returns validated metadata from a bounded graph (at most
34 revisions). Ordinary use snapshots omit endpoints, credential references
and TLS policy references; transitive view endpoints can return provider
endpoints but not credential or TLS policy references. A recursive statement
selects active state, immutable dependencies and current permissions together.
Activation locks dependency resources and reevaluates permissions. Revocation
applies to subsequent requests; it cannot retract an already returned snapshot.

Configuration supports typed protocol dialects and provider metadata for
OpenAI-compatible, OpenRouter, Groq, LiteLLM, Ollama, vLLM and custom providers.
Endpoints are HTTPS. Capability advertisement is explicit; Core does not probe
providers or assume a provider supports every operation. Model caps, modality
metadata and embedding dimensions are validated. Profile bindings are pinned,
with a role, priority, required bit and bounded parameter overrides. All pinned
dependencies are checked even when marked optional. Strategy stores ordering,
timeout, retry, concurrency and budget definitions; Backend is the executor.

**Backend delegation.** POST /core/v1/execution-snapshot is bearer-only and
disabled until a distinct execution audience and client allowlist are configured.
Security must issue an RFC 9068 RS256 grant for core.registry.execute, with
a lifetime of at most 60 seconds, unique jti, and signed core_job_id,
core_resource_id and core_revision_id claims. The subject is the user whose
local active account and transitive use grants are checked. The grant is bound
to the exact currently active Strategy revision. A durable digest of issuer,
client and jti rejects replay (409); if response delivery is uncertain,
request a newly issued grant after reconciling the job. Configuration precedence
is connection transport, model defaults, profile overrides, binding overrides.
The JSON snapshot carries pinned configuration, effective binding parameters,
opaque credential references and a deterministic SHA-256 configuration ID.
Security retains responsibility for resolving those references; no secret is
stored in the snapshot. Actual Backend and Security interoperability is open.

**Operator transfer.** core:registry:{export,import,archive,permission} require
CORE_REGISTRY_OPERATOR=enabled and a separately authorized
CORE_REGISTRY_OPERATOR_ROLE. Permission changes remain scoped to the supplied
actor's authority. Import requires source namespace, independently approved
native owner, JSON document and out-of-band credential-reference map; start
with mode check, then use apply after review. Version 1 retains immutable
resource/revision ID mappings, aborts conflicting retries and imports the whole
graph in one transaction. Export omits credential and TLS policy references.
Review and reapply site-specific TLS policy references before activation.
Archive and permission changes are operator-only until the Security step-up
contract is deployed.

## Ingestion contract and compatibility

Direct native multipart upload has a 1 MiB full HTTP request cap. The request
parser stages the uploaded file; Core reads bounded chunks and calculates SHA-256
on the same bytes it stores in PostgreSQL. The PostgreSQL quarantine is bounded
to 4 in-flight items per account, 64 total, with a ten-minute deadline.
Database constraints bind the original SHA-256, bytes, file size and format and
freeze the published original and preview. This is bounded-memory staging, not
an end-to-end unbuffered storage upload. Native Local2 URLs fall back to Rails
for database-backed media; legacy static originals are retained read-only.

The scanner and decoder communicate over separate mTLS Unix sockets. The
scanner uses a local ClamAV INSTREAM broker and refuses stale definitions or
unverifiable results. Decoder work runs in a sandboxed Pillow child that accepts
single-frame JPEG, PNG, GIF or WebP, with size, pixel, resource and timeout caps.
The adapter binds each verdict to the staged SHA-256, size, request ID and nonce.
The isolated preview is also scanned. Rails does not decode untrusted pixels.

Core rechecks membership, session, account state and IP restrictions before
publication. PostgreSQL commits the native post, original association and
preview atomically. A lost response is retried with the same Idempotency-Key;
a mismatched operation or duplicate original returns 409. Expired or rejected
staging is cleaned without deleting prior originals. Errors accumulate redacted
hourly counters. The UI exposes an account's recent uploads and failures.
Existing originals remain immutable; media retention and erasure policy is a
separate operator decision.

Direct ingestion is opt-in (CORE_DIRECT_INGESTION=1) and only works with Local2
and provisioned workers. Batch and URL import, replacement, inline upload,
avatar generation, uploaded/remote similarity search and legacy derivative
writers remain disabled. Backend-supplied validated content is not accepted:
its authenticated attestation protocol and replay handling still need a real
integration contract. Never trust a caller-supplied scan flag.
