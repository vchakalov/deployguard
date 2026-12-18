# Runbook

All commands run from the repository root unless noted. `scripts/lib.sh` defines the shared paths (`ROOT`, `WORK=.work/`, `KUBECONFIG=.work/kubeconfig`, `EVIDENCE_DIR=evidence/current/`).

## 1. Prerequisites

- `make`, `bash`, `jq`, `git`
- `docker` (for pinned scan tools and `kind`)
- `helm` >= 3.12, `kubectl`
- OpenTofu >= 1.6 or Terraform >= 1.6
- `kind` for the default local cluster (`TARGET=kind`)

Check: `make lint`

## 2. Offline checks (no cluster)

```bash
make lint    # helm lint --strict, helm template, tofu fmt/validate, bash -n
make test    # 33 offline smoke checks: manifests, schema, policies, VEX, scripts
make policy  # render chart + run the Conftest gate into evidence/current/
```

## 3. Bring up the reference app (S1)

```bash
make up                           # kind + OpenTofu apply + helm test + live smoke
# or against an existing cluster:
TARGET=existing KUBECONFIG_FILE=/path/to/kubeconfig make up
```

Open the UI:

```bash
KUBECONFIG=.work/kubeconfig kubectl -n deployguard port-forward svc/uptime-kuma 3001:3001
# http://127.0.0.1:3001
```

What `make up` does: creates/reuses the kind cluster, runs `terraform init/workspace/apply`, checks idempotency (`terraform plan -detailed-exitcode` must be 0), runs `helm test`, then `tests/smoke.sh live` (Pod Security restricted, pod Ready, uid 1000, read-only root FS, writable data volume, no mounted service-account token, HTTP check through the Service).

## 4. Evidence and supply-chain gates

```bash
make evidence   # SBOM, Trivy fs/image, Gitleaks, policy gate, bundle, optional WORM upload
```

Useful variants:

```bash
scripts/evidence.sh policy          # rerun only the policy gate
scripts/evidence.sh scan            # Trivy + Grype + vulnerability gate
scripts/evidence.sh vex-draft       # draft risk decisions for open findings
scripts/evidence.sh bundle          # rebuild the evidence tarball + SHA-256
DG_GATE_MODE=report scripts/evidence.sh all   # report without failing
DG_TOOLS=local scripts/evidence.sh policy     # use binaries from PATH
```

Output: `evidence/current/` and `evidence/deployguard-evidence-<run>.tar.gz(.sha256)`.

WORM upload (optional) — bucket must have Object Lock enabled:

```bash
export DG_S3_BUCKET=my-evidence-bucket
export DG_S3_ENDPOINT=https://minio.example.internal   # optional
export DG_WORM_MODE=GOVERNANCE DG_WORM_DAYS=365        # default
export AWS_ACCESS_KEY_ID=... AWS_SECRET_ACCESS_KEY=...
scripts/evidence.sh upload
```

## 5. Signing

The CI pipelines sign keyless (GitHub OIDC or GitLab OIDC). Locally, with a key pair:

```bash
cosign generate-key-pair
export IMAGE=registry.example/deployguard/uptime-kuma:<tag>@sha256:<digest>
export COSIGN_KEY=cosign.key COSIGN_PASSWORD=...
scripts/evidence.sh sign
```

Keyless requires `DG_SIGNER_IDENTITY_REGEXP` and `DG_OIDC_ISSUER`; verification fails if either is missing.

## 6. Drift and recovery (S4 / S5)

```bash
make drift       # inject drift, detect, reconcile, verify 0 diff + idempotent plan
make recovery    # pod kill, failed release rollback, PVC backup/restore with checksums
```

`scripts/drift.sh check` is detection-only (exit 1 if drift). `scripts/recovery.sh` covers the single-node subset; node failure and Velero restore need a multi-node cluster with object storage.

## 7. Clean up

```bash
make clean       # delete the kind cluster, .work/, evidence/, Terraform state
```

`make clean` deletes local evidence; run it only when you no longer need `evidence/current/`.

## 8. Troubleshooting

- **`neither tofu nor terraform found`** — install one or set `TF_BIN`.
- **Scanner tool fails to pull** — the tools run as pinned images; log in to the registry or use `DG_TOOLS=local` with the binaries from `scripts/install-tools.sh` (Linux).
- **`kubectl diff` shows drift after reconcile** — a label or annotation not declared by the chart remains; `scripts/drift.sh` removes the injected label explicitly.
- **Policy gate blocks a tag-only image** — set `signatureVerified: true` only when an admission controller (Sigstore policy-controller / Kyverno) has verified the image; otherwise pin the digest.
- **Vulnerability gate blocks** — run `scripts/evidence.sh vex-draft`, review and merge the decision into `risk/vex.openvex.json`, then `scripts/evidence.sh gate`.
