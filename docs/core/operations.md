# Core rootless operations

## Build and acceptance

Use Podman under a non-root account with working user namespaces. Use
`script/core/verify-rootless` for every container command. The workflow pins
Ruby, Node and PostgreSQL OCI base manifest digests. Build on an ephemeral
worker, separately from production. Pull the reviewed digests and run:

```sh
script/core/verify-rootless build --pull=never \
  --build-arg "RUBY_IMAGE=$RUBY_IMAGE" --build-arg "NODE_IMAGE=$NODE_IMAGE" \
  -t localhost/booeluo/core:review .
script/core/acceptance localhost/booeluo/core:review "$POSTGRES_IMAGE"
```

The test isolates PostgreSQL with `--network=none` and a private synthetic Unix
socket; local trust on that socket is acceptance-only. It is not used by the
production Quadlets. There is no Docker or engine socket path. Read-only
runtime and non-root are verified in the test. OCI digest promotion, signature
verification, SBOM/provenance and worker provisioning belong in reviewed
distribution CI; this repository does not apply host policies.

## Production prerequisites

Use reviewed Core-specific Quadlet templates under `deploy/core/`. Substitute
digest-pinned image refs and operator-provisioned paths, and pre-pull those
reviewed images before installing the templates as
systemd user units. Run app and DB in separate containers/namespaces; the Core
user owns the app/DB networks, and edge and decoder use separate lower-privilege
accounts. Neither edge nor decoder shares the DB network. The untrusted decoder
service is absent until its placement and sandbox are approved. Never add any
host engine socket, privileged mode, host network or plaintext port. Verify
default seccomp, active SELinux/AppArmor, host user namespace mapping, read-only
root, explicit tmpfs, process limits, disabled core dumps, mounted volume labels,
no usable egress from DB and no forwarding from the dual-homed app.
The proposed DB topology needs peer, egress and cross-user verification.

The app listens for mTLS at host loopback 8443; only reviewed ingress/workload
peers get certificates from the dedicated client CA configured for Puma.
Require dedicated issuer policy and peer-identity validation at ingress;
Puma verifies a client certificate chain to its configured CA, not a workload
SAN allowlist. Do not use a shared multipurpose CA here. Keep admin routes off
public ingress. The DB has no published port and demands client-certificate
authentication with CN mapped to the database role. The app requires
`sslmode=verify-full` using the DB DNS name and scoped CA. Certificate
provisioning, short expiry and rotation overlap are owned by Security and
distribution. A host agent must materialize private keys and runtime material
in true tmpfs, readable only by the mapped application/service UID; the
`/run/core` examples assume this. Define how swap, hibernation and dumps are
protected. Never commit persistent key material. No host modifications or
secrets are applied by these templates.

Provision the encrypted volume offline as a PostgreSQL 18 cluster before
launch. The template expects data at `/var/lib/postgresql/18/docker` and the
reviewed PostgreSQL image user mapped to 999. Verify exact image UID and
namespace before populating. Use distinct runtime and schema owner/migration
roles, no superuser/CREATEROLE/CREATEDB for Rails, limit audit/history permissions
and access to backups. The schema owner runs migrations once using an explicit
maintenance job with its own certificates. Do not give the runtime role rights
to disable triggers or modify immutable history. Validate every native SQL path
under the final role before rollout. Keep originals volume read-only pending
the reviewed publication contract; any native operation that physically
changes originals remains unavailable and needs production compatibility tests.

## Upgrade, migration, restore

1. Pin current release/digest, DB version, native attachment/originals locations
   and exact writable paths. Quiesce writers and make a consistent paired
   snapshot of PostgreSQL and media. Make an encrypted off-host copy and retain
   keys according to the owner's decision. Protect legacy credential columns.
2. Restore the paired backup in an isolated network. Reconcile counts, native
   IDs, ownership, favorites/votes, references, checksums of originals and
   schema/sequence values. A successful DB restore alone does not verify media.
3. Load the pre-Core database with `db/structure.sql` for synthetic testing or
   use `pg_restore` on a copy. Run `bundle exec rails db:migrate` as the
   migrator. Never run `db:reset` or load structure over an existing database.
   Core migrations are additive; the registry down migration refuses to discard
   history. The account migration is reversible only before linked state is in use.
4. Migrate verified accounts in reviewed batches, exercise a non-privileged
   account, suspend/revoke a synthetic user, compare core counts and test native
   reads. The Rails app, PostgreSQL, Security and any future Backend/decoder can
   restart independently. Use `/up` for process liveness after boot (cold Rails startup still requires PostgreSQL),
   `/core/v1/readiness` for registry DB reachability,
   and `/core/v1/capabilities` for installed features. OIDC probes neither
   grant authentication nor report real Security health.
5. Roll back the app image as a separate operation from the database. Keep Core
   tables if the previous approved image is schema-compatible; explicitly block
   retired credential and unsafe upload paths at ingress before any old image
   can serve. Otherwise restore the paired snapshot in isolation and reconcile
   post-snapshot writes before switching. Do not drop Core identity/revision
   tables or silently reactivate old authentication.
