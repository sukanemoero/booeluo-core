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

Use a non-root account with Podman, Quadlet, and a running systemd user
manager. Set `RUBY_IMAGE`, `NODE_IMAGE`, and `POSTGRES_IMAGE` to the reviewed
digest references in the [acceptance workflow](.github/workflows/tests.yml).
Pre-pull those images with `script/core/verify-rootless pull IMAGE`.

```sh
make build
make test
```

`make test` uses a disposable database. To deploy an independent instance,
[provision its configuration, TLS material, and storage](docs/core/operations.md#configuration-and-trust),
then run `make up`. Use `make status` and `make logs` to check it,
`make restart` to reload a deployment, and `make down` to stop it.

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
