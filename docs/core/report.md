# Core R3 implementation report

**Status:** synthetic Core acceptance passed. Production and ecosystem
acceptance remain open.

## Repository and revisions

- Repository: git@github.com:sukanemoero/booeluo-core.git
- Branch: dev, created after fetching and verifying remote HEAD of master
- Base: 0cf5826dd191de2c1571ab6376a9d6c9e8a1c374
- Tested implementation head: c2b937a613b52075b03e588c9ca519ad3d1d2087
- Implementation commits:
  - 39cc888ee81b54e1ebcf867f9757310ed1b23b4c — audit, phases and threat model
  - f95592650393aec5f4c838525d83700f8e5c73c2 — account, authentication, registry and ingestion boundary
  - 221c8be70aefed3fdad549b3b233fd976822f401 — rootless packaging, operations and CI
  - c2b937a613b52075b03e588c9ca519ad3d1d2087 — direct mTLS and request bounds

The implementation is local. No push, default-branch changes, production
migration, or changes to other repositories. The pre-existing untracked
.serena directory was preserved. For the complete file list run
git diff --name-status 0cf5826dd191de2c1571ab6376a9d6c9e8a1c374...HEAD.

## Delivered

- Additive Core account/session and registry migrations. Immutable
  issuer/subject mapping; native IDs and dormant legacy columns stay in place.
- OIDC browser code/PKCE with opaque server-side sessions, suspension and
  logout; scoped JWT access-token checks for registry reads/resolution;
  retirement of legacy HTTP credentials.
- Normalized catalog, user/group grants, immutable revisions, typed settings,
  profile bindings, compare-and-swap activation, redacted audit metadata and
  dependency authorization. Versioned API and account operator tasks.
- Fail-closed ingestion on native publication, URL import and derivatives;
  direct Active Storage routes disabled.
- Rootless builds, hardened app/DB Quadlet templates, separate liveness,
  readiness and capabilities, and a manual rootless CI workflow.
- [Phased audit](implementation.md), [contracts](contracts.md),
  [OpenAPI](openapi.yml) and [operations](operations.md).

## Actual evidence

- git fetch origin and git ls-remote --symref origin HEAD confirmed the default
  branch and exact base. The MCP code graph was not indexed for this repository;
  source verification used local reads, Git and executable checks.
- Podman 6.2.1 reported rootless=true. The rootless Containerfile build
  completed with Ruby 3.4.13, Rails 8.1.4.1, Puma 8.0.2 and ruby-jwt 3.5.0;
  asset compilation passed. Local image ID:
  sha256:268d7f1398f8fd040e993d3b95e0a94599b3a84e0c05ee06949a8766d027ca8a.
  The JWT 3.5.0 gem used for the preliminary offline fixture run had SHA256
  ae3eee40256437d0109098107a46c97e7593a39c0f54a2a2dae7eec172eea6ef.
- script/core/acceptance ran against the pinned PostgreSQL 18 base:
  **6 tests, 63 assertions, 0 failures, 0 errors, 0 skips**. Covered
  concurrent registry CAS, transitive ACL denial, invalid OIDC issuer,
  audience, signature, expiry, nonce, state and unknown key, session rotation,
  logout, CSRF, suspension, retired credential paths and publication rejection.
  OIDC requests used a test-only fixture.
- The run seeded a native user, post and favorite vote in the pre-Core schema.
  Both migrations ran; the same IDs, relationships and score survived
  migration and dump/restore into a separate synthetic database. The run
  verified non-root UID, no effective capabilities, no-new-privileges and
  read-only app root. The fixture DB had --network=none and a private Unix socket.
- The rootless Puma mTLS check accepted a valid client and rejected absent
  and untrusted client certificates, server-name mismatch and cleartext.
  This was a disposable loopback test without ingress or mesh. Cold Puma boot
  without PostgreSQL failed before opening its listener.
- Git diff checks, JavaScript and shell syntax and YAML parsing passed.
  YAML parsing was not full semantic OpenAPI or Quadlet validation.
  Consulted official Podman Quadlet, PostgreSQL 18 certificate authentication
  and Puma DSL documentation.

## Remaining acceptance gates

| Gate | Status and prerequisite |
|---|---|
| Security | Real IdP/client, legacy ownership proof, new-account provisioning, online revocation and step-up are outstanding. The test fixture does not establish Security interoperability. High-risk online administration remains restricted. |
| Registry | Native admin UI, real Backend import/export, scoped execution delegation, persistent source-ID migration ledger and operational role grants need further work. Profile overrides are not implemented. |
| Ingestion | Unavailable pending an approved scanner/isolated decoder and immutable publication/reconciliation. Existing media and backup compatibility must be checked on a restored copy before rollout. |
| Rootless production | Templates were not installed. Verify DB mTLS and no-egress topology, cross-user isolation, effective LSM/seccomp/resource controls, production peer identity, rotation, ingress and distribution. Confirm persistent key and encrypted backup policy. |
| Regression and availability | Full historical Rails suite, all legacy variants, real dependency outage/restart, media restore, native image mutations and performance were not accepted. Historical tests that inject legacy sessions or expect ungated upload/sign-up need migration to the Core boundary. |
