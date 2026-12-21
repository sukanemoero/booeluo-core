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

# Phase II release-readiness record

**Status:** Core Phase II implementation and live synthetic acceptance are
available on local dev. The release remains blocked by the historical Rails
suite, deployment qualification and real ecosystem interoperability.

- Starting dev (local and fetched origin): 8e9339e5fafb2837ec4a03e359f9b58c1308e01d
- Final tested implementation (prior to this documentation record):
  9d1856ba33b44f9dd1b900b80675651a09e538ad
- Commits: fda66147 (audit), 62e8860f (Rails UI), afd4dbd4 (deployment checks),
  bc8fb95d (accounts/OIDC), f17da7ad (registry), 0684e199 (ingestion), ac0cf450
  (live ingestion), 517090bc (delegation/BYOP), 9327091d (regression harness),
  and 9d1856ba (outage and resource measurements).
- No push, merge, production migration, or changes to other repositories.
  The existing test preview was not upgraded. The pre-existing .serena
  directory was not included. The MCP code graph was not indexed for this
  repository; local source and executable checks were used instead.
  R3 documents 20–22 were available in the supplied bundle. Documents 00–19
  were unavailable locally.

## Implementation and compatibility

- The Rails application and native PostgreSQL integer IDs remain. Migrations
  20261222120001–20261222120006 add bounded media quarantine and immutable
  publication, registry sealing and import mappings, account/identity audit
  and OIDC flows, delegated-grant replay protection, relational profile
  binding policy, and redacted ingest failure counts.
- Native direct multipart publication is operator opt-in; it reads bounded
  chunks, uses an isolated ClamAV broker and separately sandboxed decoder,
  and commits the original, preview and native post binding transactionally
  in PostgreSQL. Existing originals stay on the read-only legacy store.
  Batch/URL/replacement/inline/avatar and remote similarity writes stay closed.
- Registry contracts support resource filters, history, dependency and
  snapshot responses, typed provider/capability policy, profile overrides,
  and transfer with stable source-ID mapping. Transfers, grants and archive
  use restricted operator tasks; they do not use an online administrative
  shortcut. The delegated job contract is separate from browser/API tokens
  and returns only validated configuration and provider credential references.
  Neither Frontend nor ordinary registry callers can redeem those references.
- OIDC consumes flows once, throttles JWKS rotation checks, and distinguishes
  browser, ordinary API and execution audiences. Account operators preserve
  native IDs, record evidence references, and support controlled new members,
  identity unlinking/reactivation, suspension and group membership.
- Native Rails management surfaces view/create/revise/activate, resource
  history/ACL observations, account/group views, and ingestion status. New
  account, group, grant and archive mutations are performed through restricted
  operator procedures while Security online step-up is unavailable.
- Deployment remains Rootless Podman with read-only app and worker roots.
  ClamAV and decoder workers use distinct sockets, non-root runtime, bounded
  resources and default OCI seccomp, with the decoder child installing a
  syscall allowlist before reading untrusted bytes.
- Exact changed files: git diff --name-status 8e9339e5fafb2837ec4a03e359f9b58c1308e01d...HEAD.
  See the updated [API](openapi.yml), [integration contracts](contracts.md),
  and [migration, deployment and rollback procedures](operations.md).

## Actual local verification

- git fetch origin; git ls-remote --exit-code origin refs/heads/dev;
  git diff --check. Remote dev remained at the starting SHA.
- Rootless script/core/verify-rootless build --target runtime and its
  historical-tests target used the pinned workflow Ruby and Node manifests.
  Final synthetic Core image ID: sha256:dd8882c084ada68018114a14e37717b42d98eb163dd88a9d13585f879dc8bd02.
  Rootless worker build used Debian sha256:110eb7328fd5fe79e6ffe98b9049db1d444f645f6978f5b3575aefdf998d4dea;
  worker image ID: sha256:1765a554a03981afa51abdf280fd058bbbb9ea3003902442f6d941b0c7a88319.
- script/core/acceptance (with the three optional live-worker arguments via
  environment) executed **28 Ruby tests, 343 assertions, 0 failures,
  0 errors and 0 skips**, plus executable deployment and worker checks.
  Including live ClamAV 1.5.5 with official daily definitions 28218:
  harmless EICAR detection, authenticated native multipart valid PNG
  publication, malformed input rejection, byte-identical retrieval,
  scanner stop/restart, continued original readability, and backup/restore
  SHA-256 verification of original and preview. Synthetic fixture tests also
  cover tampering, idempotency and replay, stale worker verdicts, bounded
  admission, session/authorization revocation, concurrent CAS and sealed
  dependency writes.
- PostgreSQL 18.7: existing native user, post and vote IDs retained through
  migration and dump/restore. Certificate-only DB authentication, good client,
  wrong/absent/untrusted clients, plaintext refusal and server CA rotation
  passed locally. Direct Puma mTLS passed positive, wrong-CA, no-cert, wrong
  server name and plaintext checks. Validated rendered Quadlets with
  QUADLET_UNIT_DIRS and systemd-analyze --user --generators=true verify.
  The user manager is running and cgroup v2/seccomp are available; SELinux and
  AppArmor are not enabled on this host.
- Redocly CLI 2.98.0 lint --extends spec passed. JavaScript and shell syntax
  checks passed. The four Python sandbox/worker tests passed in the pinned
  worker container. No GitHub Actions workflow was run.
- script/core/historical-acceptance on the historical-tests build: **235
  runs, 619 assertions, 0 assertion failures, 73 errors, 0 skips**. All
  remaining errors reached the intentional legacy model-level ingestion
  refusal from test helpers that create posts using the retired file path.
  Fixture sessions now use real Core tokens and retired route tests verify
  denial. The remaining native business fixtures must migrate without
  re-enabling the unsafe publisher before claiming a green historical suite.
- One local synthetic measurement: 34-revision authorized snapshots used
  exactly 10 recursive graph statements for 10 warm requests and averaged
  5.43 ms per request. One small native multipart publication took 0.325 s.
  During live acceptance, post-scan memory samples were about 996 MB for
  ClamAV and 8.5 MB per broker. These are diagnostic samples, not throughput,
  peak memory, latency SLOs or production resource sizing.

## Acceptance classification

| Requirement | Classification | Evidence or release condition |
|---|---|---|
| A — source audit, boundary and migration plan | Implemented and verified | Fetched origin, reviewed source and R3 20–22, documented entry points and compatibility. |
| B — direct canonical image ingest, recovery, failure tracking | Implemented and verified | Real native multipart and isolated ClamAV/decoder checks, atomic PostgreSQL publication, digests, malformed input, idempotency, recovery and paired backup guidance. |
| B — legacy batch/URL/replacement/inline/avatar, externally attested Backend uploads | Intentionally deferred | Entry points fail closed. Legacy storage/derivative migration and an authenticated Backend attestation protocol need a separate release decision. No generic or unbounded streaming mode. |
| C — bounded typed registry, binding overrides, revision integrity | Implemented and verified | Validated provider/capability fields, normalized graph, sealed revisions, concurrency checks, and independent credential references. |
| C — arbitrary provider-specific parameters and conditional execution language | Not implemented | Core validates the declared typed policy; no general compatibility or arbitrary Backend conditions are claimed. |
| D — versioned read and draft/activate, graph snapshots, operator transfers | Implemented and verified | Scoped snapshots, canonical identity, CAS, semantic OpenAPI validation, source-ID mapping and idempotent import fixtures. |
| D — real Backend delegation and online transfer/archive management | Blocked by external dependency | Core-side one-time grant works with controlled signed fixtures; real Security-issued job claims, execution interoperability and step-up have not been tested. Archive/import are operator workflows. |
| E — Core account/identity lifecycle, groups, grants, local revocation | Implemented and verified | Restricted operator and account audit tests, one-time OIDC flow and key rotation, no auto-link or fallback. |
| E — external revocation, step-up, ownership evidence and recovery | Blocked by external dependency | Requires actual Security integration and reviewed operator/PKI policies. |
| F — native Rails management | Implemented but not fully verified | Authenticated Rails form workflow and scoped resources, history, audit, group and ingestion views. High-risk mutations remain in the operator workflow; full browser and accessibility acceptance remain open. |
| G — rootless builds, generated templates, TLS, backup/recovery | Implemented but not fully verified | Validated templates without installing them, local hardened containers, cert rotation, scanner restart and restore. Final Quadlet runtime, LSM, cross-user mounts, production network egress and encrypted restore still need target-host checks. |
| H — broad acceptance and native regression | Implemented but not fully verified | Core and workers pass; historical tests were run but legacy fixture errors remain. Existing production media and native destructive paths have not been accepted. |
| Performance and trusted CI | Implemented but not fully verified | Local measurements and pinned manual checks provided; no production load/capacity benchmarks or GitHub Actions outcome asserted. |
