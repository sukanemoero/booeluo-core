# Core R3 implementation and acceptance

Base: `sukanemoero/booeluo-core`, remote default `master`,
`0cf5826dd191de2c1571ab6376a9d6c9e8a1c374`. Keep upstream history and
native PostgreSQL IDs. Rails is locked to 8.1.4.1; GitHub CI specifies Ruby
3.4, PostgreSQL 18, memcached and ImageMagick, with Docker-backed services.
Use the Rails monolith with Core modules. No other service owns these tables.

| Phase | Work and exit evidence |
|---|---|
| A | Audit source, enumerate entry points and trust boundaries; establish migration and restore sequence. |
| B | Add immutable identity/account mapping, opaque sessions, verified OIDC and retirement of legacy HTTP credentials. Exercise invalid claims and local suspension. |
| C | Add resource catalog, dependency snapshots, ACL/groups, CAS and versioned API. Exercise constraints and concurrent writes. |
| D | Guard native ingestion paths and expose capability availability. Verify rejection without scanner and preserve originals. |
| E | Package for rootless Podman and document operational boundaries; verify only on disposable resources. |
| F | Record commands, results and unmet acceptance gates; leave coherent commits on dev. |

## Audit and threat model

Pinned upstream sources: `Gemfile.lock`, `db/structure.sql`, `db/migrate`,
`config/routes.rb`, `app/controllers/application_controller.rb`,
`user_controller.rb`, `admin_controller.rb`, `settings/api_controller.rb`,
`app/models/user.rb`, `post.rb`, `batch_upload.rb`, `post_controller.rb`,
`inline_controller.rb`, `config/storage.yml`, and `.github/workflows/tests.yml`.
Users have 32-bit integer IDs; posts, attribution and credentials stay where
they are. Legacy auth accepts cookies, API keys, reusable password hashes and
password parameters; login/check serialize reusable hashes. Credential routes
include signup, email change/activation, resets, invitation and API key settings.
Native post upload and batch source URLs reach Post processing; inline,
avatar, and similarity paths need separate review before accepting untrusted
files. Existing static media and Active Storage require separate inventory in
each deployment. Keep backups of both database and originals.

Threats: confused-deputy access from mesh or browser, identity mislinking,
session theft/fixation, CSRF, legacy fallback, IDOR, dependency ACL bypass,
concurrent activation, secret-bearing settings, SSRF, unsafe decode, publication
before verification, stale auth and privilege exposure from runtime controls.
Trust locally verified identity only; authorize each resource and dependency;
retain immutable historical references. Do not give Core access to signing keys,
provider secrets or container engines. Disable unavailable capabilities.

Official references: [OIDC Core](https://openid.net/specs/openid-connect-core-1_0.html),
[PKCE](https://www.rfc-editor.org/rfc/rfc7636), [JWT access token profile](https://www.rfc-editor.org/rfc/rfc9068),
[Ruby JWT](https://ruby-jwt.org/), [Rails Security Guide](https://guides.rubyonrails.org/security.html),
[PostgreSQL constraints](https://www.postgresql.org/docs/18/ddl-constraints.html),
[Quadlet](https://docs.podman.io/en/latest/markdown/podman-systemd.unit.5.html).

## Phase II audit — dev at 8e9339e5fafb2837ec4a03e359f9b58c1308e01d

Fetched origin and verified refs/heads/dev matches the local branch. The
pre-existing .serena directory remains untracked. The available R3 bundle
contains 20–22 only; 00–19 were not supplied locally.

| Boundary | Source finding and priority |
|---|---|
| Native ingest | post#create, batch#create/enqueue and BatchUpload, inline add/copy/crop and InlineImage, user#set_avatar, post#similar URL/file modes, Post::FileMethods, mirror/maintenance tasks and Active Storage. Current guards reject new writes; native callbacks rewrite EXIF, decode, generate derivatives, and write final paths before a durable transaction. Preserve these guards on unsupported routes. Build a separate staged publication path and isolated scanner/decoder/writer contract; inspect model-level and job bypasses. Pool import links existing posts; it does not ingest media. |
| Accounts and authentication | Verify OIDC start/callback, issuer/JWT type and audience, bounded cache, session token digest and native request hooks; existing test verifies claims but lacks rotation and flow replay coverage. Legacy login/check, reset/register/admin credential actions, API keys and old user cookies remain disabled. Ownership evidence, revocation, step-up and operator account/group administration need concrete boundaries. |
| Registry and authorization | Existing SQL constrains resource kind and pinned dependency revisions; history is immutable. Profile bindings are inserted before their parent under a deferred FK; existing check-on-insert sealing and grants need a concurrency review. Current API resolves IDs only, lacks history/export and sensitive controls, and active account/grants can be read in separate snapshots. Use bounded consistent reads and preserve scoped disclosure. |
| Rails UI | Native browse/search remain the regression baseline. The Core namespace has auth and JSON endpoints but no management screen. Add native views that call the same policy and service layer as the API. |
| Podman and persistence | App and DB already have distinct Quadlets and certified links. Go/No-Go for production requires effective generated units, disk permissions, LSM, resource and recovery evidence. Keep live preview and production data out of test runs. |
| Tests and docs | Existing baseline is 6 tests / 63 assertions. Exercise actual data preservation, negative cases and operational evidence. OpenAPI requires semantic validation and contract parity. |

Implementation order: establish the safe ingestion boundary and parallel
independent account/registry work; integrate the Rails management/API routes;
then rebuild, run disposable rootless acceptance and update release gates.
Real Security and Backend are external dependencies. Keep incomplete surfaces
closed; do not weaken TLS, authorization or image isolation for fixtures.
