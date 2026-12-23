# Testing and Release Qualification

## Verification

Use the pinned images and a trusted, disposable Rootless Podman runner.
[Getting Started](../../README.md#getting-started) runs Core acceptance with a
disposable PostgreSQL database.

| Check | Procedure |
| --- | --- |
| Live ingestion | Set `CORE_INGESTION_WORKER_IMAGE`, `CORE_CLAMD_IMAGE`, and `CORE_CLAMD_SIGNATURES` before running `script/core/acceptance`. Use fresh official definitions and a tmpfs `TMPDIR` for fixture keys. |
| Historical Rails suite | Build the [Containerfile](../../Containerfile) with `--target historical-tests` and the same pinned build arguments. Run `script/core/historical-acceptance TEST_IMAGE POSTGRES_IMAGE`. |
| Quadlet generation | Run `script/core/verify-quadlets` with a systemd user manager. It verifies generated units without installing them. |
| API and decoder | The [CI workflow](../../.github/workflows/tests.yml) runs Redocly semantic validation and the isolated Python decoder suite. |

## Recorded Evidence

The latest local end-to-end qualification ran against
[`9d1856b`](https://github.com/sukanemoero/booeluo-core/commit/9d1856ba33b44f9dd1b900b80675651a09e538ad)
with rootless Podman, PostgreSQL 18.7, and ClamAV 1.5.5 (official definitions
28218). No GitHub Actions result was recorded for this run.

| Check | Result |
| --- | --- |
| Core acceptance | 28 Ruby tests, 343 assertions, no failures, errors, or skips. Covered OIDC fixtures, authorization, delegation replay, immutable revisions, and concurrent activation. |
| Ingestion | Native multipart upload and byte-identical retrieval passed. ClamAV detected the harmless EICAR fixture, the decoder rejected malformed media, and accepted originals remained readable across scanner restart. Four worker tests passed. |
| Migration and restore | Legacy user, post, and vote IDs and associations were preserved. The new original and preview retained their SHA-256 digests after restore. |
| TLS and rootless deployment | PostgreSQL client certificate checks and server CA rotation passed. Puma rejected missing or untrusted client certificates, wrong server names, and cleartext. Generated Quadlets were verified without installation. |
| Historical regression | 235 tests and 619 assertions: no assertion failures, 73 errors, no skips. The errors came from fixtures using the retired native file-publication path. |

The previous foundation run at `c2b937a` passed six tests and 63 assertions
against the prior ingestion boundary.

A local 34-revision snapshot averaged 5.43 ms across ten warm requests, using
one graph statement per request. One small upload took 0.325 seconds.
Post-scan memory samples were about 996 MB for ClamAV and 8.5 MB per broker.
These measurements do not establish production capacity or throughput.

## Release Criteria

Core has passed local acceptance but is not production-qualified. Release
requires:

- A passing historical Rails suite with fixtures that use supported paths.
- Browser and accessibility checks for the full native management interface.
- Real Security and Backend integration, including external revocation,
  step-up, and delegated job authorization. Signed fixtures do not establish
  interoperability.
- Target-host verification of installed Quadlets, cross-user and network
  isolation, resource limits, LSM, platform ingress, certificate operations,
  and encrypted backup and restore. SELinux and AppArmor were not active on
  the test host.

Batch and URL imports, replacement, inline uploads, avatar generation, remote
similarity search, legacy derivative writers, and Backend scan attestations
remain disabled. Arbitrary
provider-specific parameters and a general conditional execution language are
not implemented.

## OCI image release gate

From a clean checkout of the release commit, review its successful CI run before tagging:

```bash
gh run list --workflow tests.yml --commit "$(git rev-parse HEAD)" --status success
# Proceed only after the CI run for HEAD is listed.
git tag v0.2.0
git push origin refs/tags/v0.2.0
```

Release tags and `master` pushes rerun CI before publishing to GHCR.
The publish run summary and `digests` artifact contain immutable image references.
Once `sukanemoero/booeluo` exists, optionally set the Actions secret
`BOOELUO_DISPATCH_TOKEN` with Actions write access there. Its
`update-images-lock.yml` must accept `source_repository` and `source_run_id`.
