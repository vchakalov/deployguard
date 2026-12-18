# DeployGuard

**A reference DevSecOps stack for packaging, releasing and evidencing a Docker-Compose-only open-source application on Kubernetes.**

DeployGuard is the reference implementation for the CIPHER OC#1 P1 proposal. It takes Uptime Kuma (an upstream single-container / docker-compose application) and turns it into a hardened Helm chart with OpenTofu modules, a CI/CD pipeline and a verifiable evidence bundle: SBOM, vulnerability scans, secret scan, policy gate, image signing and WORM-ready evidence.

> Reference application: [Uptime Kuma](https://github.com/louislam/uptime-kuma) 2.5.13 (`slim-rootless`), deployed as `docker.io/louislam/uptime-kuma@sha256:fcd08ebd043fbd3ab05a5d58d908d64fe72d05afab67aa0616aa7e623c4bd227`.

## Quick start

Prerequisites: `make`, `docker`, `jq`, `helm` (>= 3.12), OpenTofu or Terraform (>= 1.6), `kubectl`, and `kind` for the local cluster. Scanner/signing tools run as pinned containers when Docker is available (or as local binaries with `DG_TOOLS=local`).

```bash
# no cluster needed: chart, IaC, policies, smoke tests
make lint
make test

# one-command demo on a local kind cluster (S1 bootstrap + helm test + live smoke)
make up

# everything: lint, test, up, evidence, drift, recovery
make demo
```

Against an existing cluster:

```bash
TARGET=existing KUBECONFIG_FILE=~/.kube/config make up
```

Useful targets: `make policy` (render + Conftest gate), `make evidence` (SBOM, scans, secret scan, policy, bundle), `make drift` (S4), `make recovery` (S5), `make clean`.

## Pipeline

```
            lint (helm, tofu, bash -n, offline smoke)
                              |
                          build (buildx, linux/amd64 + linux/arm64, digest)
                              |
      +-----------+-----------+-----------+-----------+
      |           |           |           |           |
    sbom        scan      secret-scan    policy      sign
   (Syft)   (Trivy/Grype)  (Gitleaks)   (Conftest)  (Cosign keyless,
      |           |           |           |          SBOM attestation)
      +-----------+-----------+-----------+-----------+
                              |
                  evidence (bundle + SHA-256 + WORM upload)
                              |
                        release (tags: OCI chart, signed)
```

Every job calls the same `scripts/evidence.sh` steps as the local demo, so local and CI runs use the same pinned tool versions and the same gates.

## What the pipeline does

- **SBOM** — CycloneDX JSON for the image and for the repository source (Syft).
- **Scans** — Trivy misconfiguration (Helm/Dockerfile/IaC) and image vulnerabilities; Grype as a second opinion; HIGH/CRITICAL misconfigurations fail the gate.
- **Vulnerability gate** — gated severities must be covered by a recorded risk decision in `risk/vex.openvex.json` (OpenVEX); `under_investigation` is not a decision.
- **Secret scan** — Gitleaks over git history (or the directory).
- **Policy gate** — Conftest/OPA (Rego v1): no `:latest`, image pinned by digest or `deployguard.io/signature-verified=true`, requests/limits, non-root, read-only root filesystem, no privilege escalation, no privileged containers. Includes policy unit tests (`conftest verify`) and pass/fail fixtures.
- **Signing** — Cosign keyless (Sigstore OIDC) or key-based; attaches the SBOM as a CycloneDX attestation and verifies the signature. Only images that passed every gate reach the signing job.
- **Evidence bundle** — JSON results, rendered manifests, VEX decisions, metadata, a gate summary and `SHA256SUMS`; optional upload to an S3-compatible bucket with Object Lock (WORM) retention.
- **E2E scenarios** — S1 clean bootstrap, S4 drift detection and reconcile, S5 pod kill / failed release rollback / PVC backup-and-restore.

## Repository layout

```
chart/                 Helm chart for Uptime Kuma (hardened, restricted-PSS)
infra/                 OpenTofu/Terraform: namespace (PSS restricted) + Helm release
policy/                Conftest/OPA Rego policy + unit tests + fixtures
risk/                  OpenVEX risk decisions (no secrets)
scripts/               bootstrap.sh, evidence.sh, drift.sh, recovery.sh, lib.sh, install-tools.sh
app/                   Dockerfile rebuilding the upstream image from a pinned base
tests/                 offline and live smoke tests
.github/workflows/     GitHub Actions pipeline
.gitlab-ci.yml         GitLab CI pipeline
docs/                  architecture, runbook, NIS2/CRA mapping, evidence format
```

## How it maps to CIPHER P1

- Packages a Docker-Compose-only open-source app as a Helm chart with OpenTofu modules.
- Provides both GitHub Actions and GitLab CI pipelines that produce an SBOM, scan, sign and apply policy gates.
- Produces a machine-readable evidence bundle with a gate summary and SHA-256 manifest.
- `docs/nis2-mapping.md` maps the controls to NIS2 Art. 21(2)(a)–(j) and CRA SBOM/vulnerability handling.
- `docs/evidence.md` documents what is in the bundle and how it is verified.

## Tested locally

Run on 2026-12-18 with `helm` 3.22.x, `terraform` (OpenTofu-compatible HCL) and Docker:

- `make lint` — **PASS**: `helm lint --strict`, `helm template`, `terraform fmt -check -recursive`, `terraform init -backend=false && terraform validate`, `bash -n` for every script.
- `make test` — **33 passed, 0 failed**: rendered manifests, schema rejections, policy unit tests, pass/fail fixtures, tag/digest/signature behaviour, VEX validity, script syntax, Terraform formatting.
- `scripts/evidence.sh all` — SBOM (image + source), Trivy fs/image, Gitleaks and Conftest gate ran locally; `gate-summary.json` result `pass` for `misconfig`, `vulnerabilities`, `secrets`, `policy`.

Not run in this local build: multi-arch Docker build, `make up` / `make drift` / `make recovery` (requires kind), and Cosign signing (requires a registry + OIDC identity). The CI workflows include those jobs.

## License

Apache-2.0. See [LICENSE](LICENSE).
