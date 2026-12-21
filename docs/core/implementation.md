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
