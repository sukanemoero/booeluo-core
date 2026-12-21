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
verified issuer/subject ownership evidence out of band. Use Core's operator
entry point `Core::Account.link_verified!` only after reviewing both that
evidence and the intended native ID. Preserve the pending/failed states
until the review is complete. The link is immutable, collisions roll back and
succeeding retries with the same tuple are idempotent. No username/email
matching, automatic JIT linking, reusable hash export, or registration of a
credential in Core. `Core::Account.find(id).suspend!` revokes local sessions
and future local token authorization. Restricted operator access to these
methods must be separate from the online Rails database role. Approval,
evidence retention, operator audit and new native-account provisioning protocol
remain release gates.

Operators can use the `core:account:stage`, `core:account:fail`,
`core:account:link` and `core:account:suspend` Rails tasks after authorization.
Run `core:session:prune` periodically from a reviewed maintenance runner.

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
key HTTP actions are retired. State-changing native post and account endpoints covered here require POST;
native post updates now require a member for PUT as well as POST.
Old session cookies and password/API parameters
do not sign in. Native metadata, attribution and authorization checks remain.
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
IDs are opaque to consumers. Resolution returns immutable IDs only. It does
not return provider endpoints, credential references or execution authority.

An import needs an explicit map from Backend legacy resource/revision IDs to
Core IDs; resolve owners by separately approved linked native IDs, import
connections then models then profiles then strategies, preserve old dependency
revisions and source revision identifiers in the migration ledger. Translate only
allowlisted settings; reject unsupported fields and never import credentials.
Keep job execution references in Backend. On a dry run compare counts, owners,
grants and pinned dependency graphs before activating via expected generation.
No Backend database writes, inference execution, service credential resolution,
or machine delegation is implemented. Before enabling execution, Security and
Backend must agree on per-service audience, short expiry, constrained job and
resource revision authorization, online verification and redaction boundaries.
Backend retains its own job policy and execution lineage.

## Ingestion contract and compatibility

Existing originals remain readable subject to existing deployment policy.
Core returns unavailable for native post upload, batch URL import, inline
uploads and derivatives, external/file similarity search and avatar rendering.
Direct Active Storage endpoints are disabled. Reads and metadata routes don't
depend on scanning. Native validation historically moved files and JPEG EXIF was
changed before DB commit; that pipeline cannot receive a trusted scan result
and be reused for production publication.

Puma currently caps Core HTTP request bodies at 1 MiB. Before enablement,
reassess the ingress and Puma bounds together; enforce them before multipart
parsing, then stage
at most 32 MiB in private storage and hash the exact bytes. Allow JPEG, PNG,
GIF and WebP only after actual format validation and bounded decoder limits on
dimensions, pixels, frame count, runtime and memory. Use a scanner and a
separately sandboxed decoder; send bytes with an opaque operation ID over
mutually authenticated transport. Require a fresh scan result and a bounded
decode result bound to the staged digest, byte count and format. No verdict
means no commit. Recheck current user authorization before commit. A durable
operation row must persist pending/published status and the verified digest;
write originals byte-identically under an immutable key, publish the DB
reference only after verifying storage, and reconcile uncertain writes by the
operation ID and digest. Previews must come from isolated decode and must not
replace originals. Purge uncommitted staged files on timeout and reconcile
orphans. Similarity must never delete data. No scanner/decoder, store
publication, or retry protocol is enabled in R3 until this contract is tested.
