# Core Architecture

Core is a modular Rails application derived from Moebooru. PostgreSQL is its
system of record. The registry and native management interface are part of the
Rails application.

## Service Boundaries

| Component | Responsibility |
| --- | --- |
| Core | Booru data and media, application accounts and roles, identity mappings, groups, access control, versioned AI resource definitions, and authorized snapshots. |
| Security | Centralized sign-in, credential and secret management, signing keys, and PKI. |
| Backend | Jobs, processing workers, inference, embeddings, and execution state. |
| Frontend | Product UI, gateway, and browser session boundary for its own clients. |
| Booeluo platform | OCI distribution, deployment coordination, ingress, and service mesh. |

The platform handles production ingress. Security and Backend use Core's
[integration contracts](contracts.md) rather than sharing its database.

## Data and Authorization

Core preserves native user IDs, post IDs, attribution, tags, favorites, votes,
and pools. Local account records map external issuer and subject pairs to
native users; Core does not match identities by username or email. It owns
account state and permissions. Security owns authentication.

Connections, Models, Profiles, and Strategies reference immutable revisions.
Models pin Connection revisions, Profiles bind Model revisions, and Strategies
pin Profile revisions. Activation checks the expected resource generation and
revalidates access to affected dependencies. Archival preserves history.
PostgreSQL foreign keys and constraints protect ownership, revision links,
and grants. Validated settings use JSONB; provider secrets stay outside Core.

Authorization combines active account state, native role, resource ownership,
and explicit user or group grants. Administrative role alone does not bypass
registry permissions. The management UI supports viewing resources, creating
drafts, and activating revisions. Account and group administration, permission
changes, and archival use restricted operator tasks.

## Media and Trust Boundaries

PostgreSQL stores newly published originals and previews. Legacy originals
remain on a read-only media mount. Scanning and decoding run outside Rails, and
neither worker has access to the Core database or writable canonical media.

The application, database, and ingestion workers run in separate rootless
containers. The database is private, and the application does not require a
public listener. See [operations](operations.md) for the supported topology.
