# Booeluo Core

Booeluo Core is a Rails and PostgreSQL image board based on
[Moebooru](https://github.com/moebooru/moebooru). It provides a native web
interface, application administration, and versioned APIs.

## Architecture

Core is authoritative for Booru data and media, application accounts and
identity mappings, groups, roles, resource permissions, AI resource definitions,
immutable revisions, and authorized configuration snapshots.

Security owns centralized authentication, secrets, and PKI. Backend owns
inference, jobs, and worker orchestration. The Booeluo platform owns
distribution, ingress, and platform-wide deployment. Core is private by default
and requires neither a public IP nor a directly exposed public port.

## Features

- Native Booru browsing, search, and management.
- OIDC sign-in with local application authorization.
- Versioned Connections, Models, Profiles, and Strategies, with dependency
  checks and scoped configuration snapshots.
- Opt-in direct image upload with isolated malware scanning and decoding.

## Requirements

- Rootless Podman is mandatory.
- PostgreSQL 18 and dedicated TLS material for deployment.
- A Security OIDC provider for sign-in.
- ClamAV and isolated decoder workers when direct uploads are enabled.

## Getting Started

From the repository root, set `RUBY_IMAGE`, `NODE_IMAGE`, and `POSTGRES_IMAGE`
to the pinned image references in the [acceptance workflow](.github/workflows/tests.yml).

```sh
for image in "$RUBY_IMAGE" "$NODE_IMAGE" "$POSTGRES_IMAGE"; do
  script/core/verify-rootless pull "$image" || exit 1
done

script/core/verify-rootless build --pull=never --target runtime \
  --build-arg "RUBY_IMAGE=$RUBY_IMAGE" --build-arg "NODE_IMAGE=$NODE_IMAGE" \
  -t localhost/booeluo/core:review .

script/core/acceptance localhost/booeluo/core:review "$POSTGRES_IMAGE"
```

The acceptance run uses a disposable database. For deployment, follow the
[operations guide](docs/core/operations.md).

## Documentation

- [Architecture](docs/core/implementation.md)
- [Integration contracts](docs/core/contracts.md)
- [OpenAPI specification](docs/core/openapi.yml)
- [Operations](docs/core/operations.md)
- [Testing and release qualification](docs/core/report.md)

## Development Status

Local Phase II acceptance passed. The historical Rails regression suite,
live Security and Backend integration, and production deployment qualification
remain open. See [release criteria](docs/core/report.md#release-criteria).

## License

See [LICENSE](LICENSE) for the terms and the upstream copyright notices for
Albert Yi and nanaya.
