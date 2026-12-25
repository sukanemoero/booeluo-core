# Core Operations

## Deployment

Run from the repository root as the dedicated non-root deployment user. Use
Podman with Quadlet, a running systemd user manager, and `flock`, `curl`,
and OpenSSL. The same targets can be called by the Booeluo orchestrator.

| Target | Behavior |
| --- | --- |
| `make build` | Builds the Rails image from locally available `RUBY_IMAGE` and `NODE_IMAGE`. With `DEBIAN_IMAGE`, also builds the ingestion worker image. |
| `make up` | Validates configuration and Quadlets, starts PostgreSQL, Core and configured workers, and waits for authenticated readiness. Repeating it leaves healthy containers running. |
| `make down` | Stops Core before PostgreSQL. Preserves the database, media, network and Quadlet definitions. |
| `make restart` | Validates before stopping, applies changed Quadlets, and waits for readiness. Restart cannot change the installed instance’s database storage path. |
| `make status` | Reports systemd unit state, HTTPS liveness, reported capabilities, and registry readiness. |
| `make logs` | Shows the last 100 journal entries for the installed instance’s units. |
| `make test` | Runs the existing Core acceptance suite against an isolated PostgreSQL instance. |

The generated units remain installed in the user’s Quadlet directory;
the lifecycle does not enable boot startup. Use `make up` after reboot once
the runtime files are provisioned. Lifecycle operations are serialized per
user manager. A failed or timed-out startup returns nonzero and leaves its
units available for diagnosis and recovery. The lifecycle script returns
`0` on success, `1` for absent/unready state or readiness timeout, and `2`
for rejected configuration, ownership checks, or lock contention. GNU Make
reports a failed recipe as exit `2`; automation that needs to distinguish
script exit codes can invoke `scripts/core-lifecycle` with the same target names.

## Configuration and Trust

Export deployment settings or pass them to Make as environment assignments.
Use the same deployment settings for subsequent calls. Do not put credentials
in the checkout, build context, environment file, or command arguments.

| Setting | Default or requirement |
| --- | --- |
| `CORE_INSTANCE` | `booeluo-core`; use `booeluo-core-<suffix>` for other instances. |
| `CORE_IMAGE` | `localhost/booeluo/core:local`. Supply a reviewed image reference for deployment. |
| `POSTGRES_IMAGE` | Required for deployment and tests. Use a locally available reviewed PostgreSQL 18 image. |
| `CORE_CONFIG` | `${XDG_CONFIG_HOME:-$HOME/.config}/<instance>/core.env`. Start from [core.env.example](../../deploy/core/core.env.example). |
| `CORE_DATA_DIR` | `${XDG_DATA_HOME:-$HOME/.local/share}/<instance>`; must contain a `media` directory, mounted read-only. |
| `CORE_DB_STORAGE` | `$CORE_DATA_DIR/postgres`; optionally use a provisioned Podman volume named `<instance>-postgres` by setting this to `<instance>-db.volume`. |
| `CORE_RUNTIME_DIR` | `$XDG_RUNTIME_DIR/<instance>` on tmpfs. Provision the subdirectories below. |
| `CORE_PROBE_DIR` | `$CORE_RUNTIME_DIR/probe`; private, host-only probe credentials. |
| `CORE_PORT` | `8443`, bound on `127.0.0.1` only. Set a unique port for each local instance. |
| `CORE_READY_TIMEOUT` | `90` seconds; accepts 1–600. |
| `CORE_PLATFORM_NETWORK` | Unset by default. An existing internal Podman network, attached to Core only after the platform provisions restricted ingress and destination-specific egress. |

Use separate paths and storage for each instance. The non-secret environment
file accepts plain `KEY=value` assignments, with `CORE_PUBLIC_HOST` set to
the DNS name in the Puma server certificate. List any other names that peers
use, such as `127.0.0.1` or a network alias, in `CORE_ALLOWED_HOSTS`. Omit OIDC settings for independent
operation without centralized sign-in. Readiness depends on registry database
access; OIDC availability and optional ingestion do not gate it.

Provision these files from Security or the host's approved material provider:

- `app/`: `core_session_key`, `core_database_url`, `core_tls_cert`,
  `core_tls_key`, `core_tls_ca`, and the PostgreSQL client certificate,
  key, and server CA referenced from the URL.
- `db/`: `db.pem` (server certificate for `core-db`), `db-key.pem`,
  and `client-ca.pem` (dedicated database client CA).
- `probe/`: `client.pem`, `client-key.pem`, `server-ca.pem` (Puma server
  CA). The probe client must be trusted by Puma’s client CA.

Restrict private keys and secret files to the deployment user (mode `0600`
or `0400`); use service-readable files with the Quadlet keep-id mappings.
The Rails URL must identify certificate role `core_runtime` on `core-db`
with no password and use `sslmode=verify-full`, `sslrootcert`, `sslcert` and
`sslkey` pointing to files under `/run/core`. Issue the database client
certificate with the same CN as the role. Use distinct runtime, migration and
operator roles. The runtime role must not own the schema, alter it, disable
triggers or administer roles. The [supplied PostgreSQL policy](../../deploy/core/pg_hba.conf.example)
allows certificate authentication only; Puma also requires a client certificate.

PostgreSQL has no host port mapping and stays on its instance’s internal
network. Without the optional platform network, Core has no external route.
The platform owns ingress and must permit only required egress destinations,
such as Security’s OIDC token and JWKS endpoints, before attaching the network.
It also owns cross-service startup, release/configuration pinning, and
platform acceptance. Core owns its database, canonical storage, migration
procedures and local lifecycle. Run the targets under the Core service user
without copying the database credentials or private keys into the orchestrator.

| Endpoint | Purpose |
| --- | --- |
| `/up` | Process liveness after startup. Cold startup requires PostgreSQL. |
| `/core/v1/readiness` | Registry schema and database reachability. |
| `/core/v1/capabilities` | Configured features; individual requests still enforce dependencies and authorization. |

## Operator Access

Account tasks use `core:account:{stage,fail,link,provision,suspend,unlink,reactivate}`.
Group tasks use `core:group:{create,add_member,remove_member}`. Require
`CORE_ACCOUNT_OPERATOR=enabled`, an effective `CORE_ACCOUNT_OPERATOR_ROLE`,
audit-insert permission, and opaque `CORE_ACCOUNT_OPERATOR_REF` and
`CORE_ACCOUNT_EVIDENCE_REF` values. Supply the verified tuple through
`CORE_VERIFIED_ISSUER` and `CORE_VERIFIED_SUBJECT` when required.

Registry tasks use `core:registry:{export,import,archive,permission}`, with
`CORE_REGISTRY_OPERATOR=enabled` and an authorized `CORE_REGISTRY_OPERATOR_ROLE`.
Import requires an approved native owner, source namespace,
`CORE_REGISTRY_IMPORT_FILE`, and an out-of-band reference map in
`CORE_REGISTRY_REFS_FILE`. Use `check` before `apply`. Confirm ownership
and actor permissions before running any operator mutation.

## Ingestion Workers

Export `CORE_INGESTION=1`, set `CORE_DIRECT_INGESTION=1` in the Core
environment file, and supply locally available `CORE_INGESTION_WORKER_IMAGE`
and `CORE_CLAMD_IMAGE` references. Set `CORE_CLAMD_SIGNATURES` to a directory of
current official signatures. The scanner adapter, ClamAV, and decoder run as
separate network-disabled containers. Update signatures with a separate
updater, then reload or restart ClamAV.

Use dedicated mTLS identities for `rails.core.internal`,
`scan.core.internal`, and `decode.core.internal`. Under `CORE_RUNTIME_DIR`, provision
`sockets/scan`, `sockets/decode`, and `sockets/clamd` and the app mount
points `$runtime/sockets/scan` and `$runtime/sockets/decode`. Put `cert`, `key`, and `client_ca` in each
of `scan/` and `decode/`, and `ingestion_cert`, `ingestion_key`, and
`ingestion_ca` in `app/`. Enable only after trust and socket checks pass. Use Local2 with default media URLs; direct upload
is unavailable with custom file hosts or pretty image URLs.

Schedule `core:session:prune`, `core:ingestion:prune`, and
`core:execution:prune` from a protected maintenance runner.

## Storage Initialization, Migration, and Rollback

Before the first startup, initialize the empty encrypted PostgreSQL storage at
`18/docker` relative to the storage mount using the selected image's
`initdb`, with the runtime mapping (`--userns=keep-id:uid=999,gid=999`,
`--user=999:999`). Use a separate DBA role and reject unauthenticated access.
In a protected provisioning session, create the Core database and scoped roles,
then restore the approved schema or backup and run the reviewed pending
migrations. Provision encrypted media storage at `$CORE_DATA_DIR/media`;
an empty directory is sufficient if there is no legacy media to import.
Lifecycle targets do not initialize or reset the cluster, apply SQL
migrations, or create keys.


1. Pin the release, database version, and media paths. Quiesce writers and
   take an encrypted, consistent backup of PostgreSQL and legacy media.
2. Restore both in isolation. Verify native IDs, associations, revisions,
   grants, and original and preview digests. Check database sequences.
3. Run the Core image with `--migrate` and the migration role's database
   material (see [installation](install.md#3-install--start)). It enforces the
   same verified TLS policy as the runtime. The image has no `psql`, so plain
   `rails db:migrate` fails on an empty database; `--migrate` seeds an empty one from
   [db/structure.sql](../../db/structure.sql), refuses a non-empty database
   without migration history, and otherwise runs only pending migrations.
4. Test native reads and authorized writes before switching traffic. Keep
   the legacy media mount read-only.
5. For rollback, retain Core tables and confirm the previous image can read
   the current schema and database-backed media. Keep retired authentication
   and unsafe upload routes blocked. If incompatible, restore the paired
   backup in isolation and reconcile post-backup writes before switching.
