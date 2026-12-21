# Core Operations

## Deployment

Use the [Rootless Podman build](../../README.md#getting-started) and
[Quadlet templates](../../deploy/core). Render templates with pinned images
and deployment-specific paths. Pre-pull the images, then install the rendered
files as systemd user units through the Booeluo platform.

Provision an encrypted PostgreSQL 18 volume at
`/var/lib/postgresql/18/docker` for the supplied DB unit. Confirm the selected
image's UID and namespace mapping before populating it. Keep the database on its
internal network with no host port or internet route. The app template exposes
mTLS only on host loopback at port 8443. Keep management routes off public ingress.

Validate cross-user isolation, network egress, seccomp, available LSM controls,
resource limits, and read-only mounts on the target host. Do not use privileged
containers, host networking, or container-engine sockets.

## Configuration and Trust

Use [core.env.example](../../deploy/core/core.env.example) for non-secret
configuration. Mount the session key, database URL, and TLS material at
`/run/core` on tmpfs, readable only by the mapped service UID. The
[runtime entrypoint](../../script/core/runtime) lists the required filenames.
Security supplies and rotates certificates; review swap, dumps, and backup
protection for key material.

The database requires certificate authentication. The Rails connection must
use `sslmode=verify-full`, the database DNS name, and its scoped CA. Separate
runtime, migration, and operator database roles. The runtime role must not
disable triggers, alter schema, or administer roles. Use a dedicated client CA
for Puma; certificate-chain validation is not a workload SAN allowlist.

| Endpoint | Purpose |
| --- | --- |
| `/up` | Process liveness after startup. Cold startup requires PostgreSQL. |
| `/core/v1/readiness` | Registry database reachability. |
| `/core/v1/capabilities` | Configured features, not dependency health or authorization. |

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

Build the [worker image](../../deploy/core/ingestion/worker.build) with the
pinned Debian image from the [acceptance workflow](../../.github/workflows/tests.yml).
Provision the scanner adapter, ClamAV, and decoder as separate network-disabled
containers. Update official ClamAV definitions in a separate updater, mount
them read-only, and reload or restart ClamAV.

Use dedicated mTLS identities for `rails.core.internal`,
`scan.core.internal`, and `decode.core.internal`. Provision the worker Unix
socket directories and the app-side `scan` and `decode` mount points under
`/run/core`. Enable the
[ingestion drop-in](../../deploy/core/ingestion/app-ingestion.conf.in) only after
peer and socket checks pass. Use Local2 with default media URLs; direct upload
is unavailable with custom file hosts or pretty image URLs.

Schedule `core:session:prune`, `core:ingestion:prune`, and
`core:execution:prune` from a protected maintenance runner.

## Migration, Backup, and Rollback

1. Pin the release, database version, and media paths. Quiesce writers and
   take an encrypted, consistent backup of PostgreSQL and legacy media.
2. Restore both in isolation. Verify native IDs, associations, revisions,
   grants, and original and preview digests. Check database sequences.
3. Run `bundle exec rails db:migrate` with the migration role. Use
   [db/structure.sql](../../db/structure.sql) only to seed disposable tests,
   never to overwrite an existing database.
4. Test native reads and authorized writes before switching traffic. Keep
   the legacy media mount read-only.
5. For rollback, retain Core tables and confirm the previous image can read
   the current schema and database-backed media. Keep retired authentication
   and unsafe upload routes blocked. If incompatible, restore the paired
   backup in isolation and reconcile post-backup writes before switching.
