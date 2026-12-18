# Evidence bundle

`scripts/evidence.sh` writes everything to `evidence/current/` and then packs it into `evidence/deployguard-evidence-<run-id>.tar.gz` with a sibling `.sha256`. The same directory is uploaded by CI as artifacts and can optionally be uploaded to S3-compatible storage with Object Lock (WORM).

## Contents

| File | Produced by | What it proves |
|---|---|---|
| `sbom-image.cdx.json` | Syft (image) | CycloneDX SBOM of the image under test |
| `sbom-source.cdx.json` | Syft (directory) | CycloneDX SBOM of the repository source |
| `trivy-fs.json` | Trivy fs | Misconfiguration and repository vulnerability results |
| `trivy-image.json` | Trivy image | Image vulnerabilities |
| `grype-image.json` | Grype (optional) | Second-opinion image scan (non-gating) |
| `gitleaks.json` | Gitleaks | Committed-secret findings (empty list = none) |
| `rendered-manifests.yaml` | Helm template | Exact manifests rendered for the image digest |
| `policy-results.json` | Conftest/OPA | Policy gate results (pass/fail messages) |
| `cosign-verify.json` | Cosign verify | Verified signatures for the digest-pinned image |
| `gate-misconfig.json` | evidence.sh gate | HIGH/CRITICAL misconfiguration gate |
| `gate-vulnerabilities.json` | evidence.sh gate | Gated findings and whether each has a VEX decision |
| `gate-secrets.json` | evidence.sh gate | Secret scan gate |
| `gate-policy.json` | evidence.sh gate | Policy gate |
| `gate-signature.json` | evidence.sh sign | Signature verification gate |
| `risk-decisions.openvex.json` | copy of `risk/vex.openvex.json` | Risk decisions used for the vulnerability gate |
| `gate-summary.json` | evidence.sh bundle | Aggregated result: `pass`, `blocked` or `incomplete`, plus `missing_required` |
| `metadata.json` | evidence.sh bundle | Run id, git commit, image, gate mode, CI system, pinned tool versions, timestamp |
| `bootstrap.json`, `drift.json`, `recovery.json` | scenario scripts | S1/S4/S5 reports (when those scenarios ran) |
| `drift-*.diff`, `drift-check.diff` | drift.sh | Drift evidence (before/after) |
| `SHA256SUMS` | evidence.sh bundle | Checksums of every file in the bundle |

The exact file list evolves; `SHA256SUMS` is the authoritative manifest for a bundle.

## Gate semantics

- `pass` — every required gate ran and none blocked.
- `blocked` — at least one gate returned `blocked`.
- `incomplete` — one of the required gates (`misconfig`, `vulnerabilities`, `secrets`, `policy`) did not run.

A crashed job therefore cannot silently produce a passing bundle.

## Reproducing and verifying

```bash
make evidence
cat evidence/current/gate-summary.json
sha256sum -c evidence/current/SHA256SUMS
# or on macOS: (cd evidence/current && shasum -a 256 -c SHA256SUMS)
```

Verify the tarball:

```bash
sha256sum -c evidence/deployguard-evidence-*.tar.gz.sha256
tar -tzf evidence/deployguard-evidence-*.tar.gz | head
```

## WORM storage

`scripts/evidence.sh upload` writes the tarball and its `.sha256` with S3 Object Lock retention:

- `DG_S3_BUCKET` — required, bucket created with Object Lock enabled;
- `DG_S3_ENDPOINT` — optional (e.g. MinIO);
- `DG_S3_PREFIX` — prefix, default `deployguard`;
- `DG_WORM_MODE` — `GOVERNANCE` (default) or `COMPLIANCE`;
- `DG_WORM_DAYS` — retention days (default 365).

Credentials come only from standard `AWS_*` environment variables.

## VEX workflow

1. `scripts/evidence.sh scan` — blocked findings are listed in `gate-vulnerabilities.json`.
2. `scripts/evidence.sh vex-draft` — writes `risk/vex.draft.openvex.json` with `under_investigation` statements.
3. A human edits `risk/vex.openvex.json` (`not_affected` with justification, `fixed`, or `affected` with `action_statement`) and commits.
4. `scripts/evidence.sh gate` — re-evaluates the vulnerability gate from the existing scan.
5. `scripts/evidence.sh bundle` — includes the decisions in the bundle.

`under_investigation` is deliberately not accepted as a decision.
