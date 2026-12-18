# Architecture

DeployGuard has four layers: the application, the deployment layer, the supply-chain pipeline and the evidence layer.

```
+----------------------------- Kubernetes cluster -----------------------------+
| namespace deployguard (Pod Security Admission: restricted)                   |
|                                                                              |
|  +---------------------------- Deployment -------------------------------+   |
|  | uptime-kuma (1 replica, Recreate)                                    |   |
|  |  non-root uid 1000, read-only root FS, drop ALL, seccomp Runtime    |   |
|  |  probes: startup / liveness / readiness -> /api/entry-page           |   |
|  |  volumes: PVC /app/data (SQLite), emptyDir /tmp                      |   |
|  +----------------------------------------------------------------------+   |
|  Service (ClusterIP :3001)  --  optional Ingress                             |
|  ServiceAccount (token not mounted)                                          |
+------------------------------------------------------------------------------+

  chart/   Helm (templates, values, values.schema.json)
  infra/   OpenTofu/Terraform: namespace + helm_release (atomic, wait, rollback)
  policy/  Conftest/OPA gate over rendered manifests
  CI       GitHub Actions / GitLab CI -> scripts/evidence.sh
  evidence bundle -> S3-compatible storage with Object Lock (optional, WORM)
```

## Application packaging

`chart/` packages Uptime Kuma, which upstream ships only as a docker-compose file and a prebuilt image:

- image pinned by digest (`repo:tag@sha256:...`), multi-arch upstream index;
- single replica with `Recreate` strategy (SQLite single-writer);
- non-root UID/GID 1000, `readOnlyRootFilesystem: true`, `allowPrivilegeEscalation: false`, all capabilities dropped, `seccompProfile: RuntimeDefault`;
- startup, liveness and readiness probes on `/api/entry-page`;
- CPU/memory requests and limits;
- PVC for `/app/data` (kept on uninstall by default) and an emptyDir for `/tmp`;
- optional Ingress; `values.schema.json` rejects `:latest`, `replicaCount != 1`, a writable root filesystem and malformed digests.

The pipeline builds its own image from the pinned upstream base (`app/Dockerfile`) for `linux/amd64` and `linux/arm64`, so the artifact that is scanned, signed and deployed is built by the pipeline.

## Deployment layer

`infra/` creates the namespace with Pod Security Admission `restricted` enforced by the API server, then installs the Helm release:

- `atomic = true`, `cleanup_on_fail = true`, `wait = true` — a failed release rolls back automatically;
- image repository, tag and digest are variables; `image_digest` must be a valid sha256 or empty;
- cloud-agnostic: only needs a kubeconfig path (kind, k3s or managed Kubernetes);
- `terraform fmt -check` and `terraform validate` pass; OpenTofu is the preferred binary, Terraform >= 1.6 works with the same HCL.

## Supply-chain pipeline

Both CI systems and the local `Makefile` call `scripts/evidence.sh`:

| Step | Tool | Output |
|---|---|---|
| SBOM | Syft | CycloneDX JSON for image and source |
| Config/vuln scan | Trivy | `trivy-fs.json`, `trivy-image.json`, misconfig gate |
| Second opinion | Grype | `grype-image.json` (non-gating) |
| Secret scan | Gitleaks | `gitleaks.json` |
| Policy gate | Conftest / OPA | `rendered-manifests.yaml`, `policy-results.json` |
| Sign | Cosign | signature + CycloneDX attestation + `cosign-verify.json` |
| Bundle | jq/tar/sha256 | `gate-summary.json`, `metadata.json`, `SHA256SUMS`, `.tar.gz` |

Tools are pinned by version (or image digest) in `scripts/lib.sh`; local runs use the same pinned containers as CI when Docker is present.

## Gates and failure behaviour

- **Misconfig**: HIGH/CRITICAL failures block.
- **Vulnerabilities**: findings at or above `DG_VULN_SEVERITY` (default `CRITICAL`) must have a decision in `risk/vex.openvex.json` (`not_affected`, `fixed`, or `affected` with an `action_statement`).
- **Secrets**: any finding blocks.
- **Policy**: any Rego deny blocks.
- **Incomplete run**: a required gate that never ran makes the bundle `incomplete`, so a crashed job cannot become a silent pass.
- **Signing** only runs after build, SBOM, scan, secret-scan and policy all succeed.
- **Evidence**: the final job fails if `gate-summary.json` is not `pass`.

## Drift and recovery scenarios

- `scripts/drift.sh` — baseline `kubectl diff` against the release manifest, injects drift (scale 0, env change, label), detects it, reconciles with Helm and verifies zero diff and an idempotent OpenTofu re-plan.
- `scripts/recovery.sh` — deletes the pod (self-heal), performs a failing Helm upgrade with `--atomic` (automatic rollback), deletes the PVC and restores `/app/data` from a backup verified by SHA-256.

Node failure and object-storage restore (Velero) require a multi-node cluster and are part of the validation plan, not of the single-node script.
