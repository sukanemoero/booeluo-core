# Booeluo Core — Standalone Installation (Rootless Podman)

## Prerequisites
- Linux with Rootless Podman (`podman info --format '{{.Host.Security.Rootless}}'` -> `true`)
- `podman` >= 5.x, `systemd --user` (Quadlet), `make`, `openssl`, `curl`
- Pulled pinned base images (`RUBY_IMAGE`, `NODE_IMAGE`, `POSTGRES_IMAGE`, `DEBIAN_IMAGE`, and ClamAV `1.5.5` if enabling ingestion)

## 1. Configure
```bash
mkdir -p -m 0700 "$HOME/.config/booeluo-core" "$XDG_RUNTIME_DIR/booeluo-core"/{app,db,probe} "$HOME/.local/share/booeluo-core"/{media,postgres}
cp deploy/core/core.env.example "$HOME/.config/booeluo-core/core.env"
```

| Variable | Default | Notes |
| --- | --- | --- |
| `CORE_DB_MODE` | `managed` | `managed` (local PG18 `/var/lib/postgresql`) or `external` (skips `core-db`) |
| `CORE_PUBLIC_HOST` | `core.example.invalid` | Must match server cert SAN |
| `CORE_ALLOWED_HOSTS` | unset | Extra exact `Host` names, comma-separated, e.g. `127.0.0.1,localhost,core.internal`; each needs a server cert SAN. Any other `Host` gets HTTP 403 |
| `CORE_PORT` | `8443` (or `18444`) | Bound to `127.0.0.1` loopback only |
| `CORE_DIRECT_INGESTION` | `0` | Set `1` only with ClamAV `1.5.5` + scan/decode workers |
| `CORE_MAX_UPLOAD_BYTES` | `16777216` | Unified 16 MiB limit (`1048576..67108864`) |
| `CORE_CLAMD_IMAGE` | `docker.io/clamav/clamav@sha256:ca5bf3e0...` | Pinned ClamAV `1.5.5` digest |
| `CORE_EXECUTION_ALLOWED_ACT_SUBS` | `spiffe://security.example.internal/workload/backend` | Allowed `act.sub` + peer SAN |

Put runtime material (`0600` for secrets/keys) in `$XDG_RUNTIME_DIR/booeluo-core/app/`:
- `core_session_key` (>= 64 bytes random secret)
- `core_database_url` (`postgresql://core_runtime@core-db:5432/booeluo_core?sslmode=verify-full&sslrootcert=/run/core/db_ca&sslcert=/run/core/db_cert&sslkey=/run/core/db_key`)

## 2. TLS Certificates
Place cert files (read-only mount, private keys `0600`):
- `app/core_tls_ca` — trusted Root CA bundle
- `app/core_tls_cert` / `app/core_tls_key` — Puma mTLS server cert (SAN: `127.0.0.1`, `localhost`, `core.local`)
- `db/db.pem` / `db/db-key.pem` / `db/client-ca.pem` — managed PG18 TLS (omitted when `CORE_DB_MODE=external`)
- `probe/server-ca.pem`, `probe/client.pem`, `probe/client-key.pem` — local mTLS readiness probe identity

## 3. Install & Start
```bash
# 1) Build Core image (and ingestion worker image if enabling uploads)
make build

# 2) Provision PostgreSQL roles (see deploy/core/provision.sql.example) and run explicit migrations
#    (using core_migrator role; routine `make up` never runs migrations).
#    <migrator-dir> is a separate tmpfs directory with only core_database_url (role core_migrator,
#    sslmode=verify-full) and the db_ca, db_cert and db_key it references. Keys are 0600.
#    Works on an empty database without psql. Add -e CORE_DB_MODE=external for external PostgreSQL.
podman run --rm --pull=never --network=<db-net> --userns=keep-id:uid=1000,gid=1000 --user 1000:1000 \
  --read-only --cap-drop=all --security-opt=no-new-privileges \
  --tmpfs /tmp:mode=1777 --tmpfs /app/tmp:mode=1777 --tmpfs /app/log:mode=1777 \
  --volume "<migrator-dir>:/run/core:ro,z" localhost/booeluo/core:local --migrate

# 3) Start Core Quadlets
CORE_PORT=18444 POSTGRES_IMAGE=docker.io/library/postgres@sha256:64c8b0d31e4ab6ea665e8426ea406a94bf52de3c05b3a4a8bf713704eefa9328 make up
```

## 4. Verify
```bash
curl --fail --cacert /path/to/ca.crt --cert /path/to/client.crt --key /path/to/client.key \
  https://127.0.0.1:18444/core/v1/readiness
```
This URL requires `127.0.0.1` in `CORE_ALLOWED_HOSTS`; otherwise use `CORE_PUBLIC_HOST`.
Expected: HTTP `200` with `{"registry":true,"ingestion":true}` (or `false` when `CORE_DIRECT_INGESTION=0`).

## 5. Connect to Peer Services
| Peer | Variable(s) | Example |
| --- | --- | --- |
| Security (OIDC) | `CORE_OIDC_ISSUER`, `CORE_OIDC_JWKS_URL`, `CORE_OIDC_API_AUDIENCE`, `CORE_OIDC_API_CLIENTS` | `https://localhost:18443/realms/booeluo`; JWKS on `https://security-keycloak:8443` (`core-api`, `frontend-gateway`) |
| Security (private CA) | `SSL_CERT_FILE` | `/run/core/oidc_ca`: CA bundle for Security's certificate, placed in the app runtime directory. Without it, Core rejects every token when Security uses a private CA |
| Execution Delegation | `CORE_OIDC_EXECUTION_AUDIENCE`, `CORE_OIDC_EXECUTION_CLIENTS`, `CORE_EXECUTION_ALLOWED_ACT_SUBS` | `core-execution`, `core-backend-execution`, `spiffe://security.example.internal/workload/backend` |

## 6. Lifecycle
```bash
make status    # Liveness, capabilities, and readiness
make restart   # Apply config changes without deleting data
make down      # Stop units; preserves persistent storage and external DBs
```

## More Details
- Operations & recovery: [docs/core/operations.md](operations.md)
- Contracts & v1.2 endpoints: [docs/core/contracts.md](contracts.md)
- OpenAPI specification: [docs/core/openapi.yml](openapi.yml)
