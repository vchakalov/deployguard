# NIS2 and CRA mapping

The pipeline is a reference control set for packaging and releasing an open-source application. It does **not** claim to make an organisation NIS2-compliant on its own; it produces technical controls and audit evidence that support the following NIS2 Art. 21(2) measures and CRA obligations.

## NIS2 Directive (EU) 2022/2555, Art. 21(2)

| NIS2 Art. 21(2) measure | DeployGuard control | Evidence |
|---|---|---|
| (a) risk analysis and information system security policies | Policy as code (Conftest/OPA Rego); IaC; drift detection; documented runbook | `policy-results.json`, `gate-policy.json`, `drift-*.diff`, `docs/runbook.md` |
| (b) incident handling | Reproducible release process; failed Helm release rolls back automatically (`--atomic`); pod self-heal | `recovery.json`, CI logs |
| (c) business continuity and crisis management | Backup/restore of persistent data verified by SHA-256; recovery script | `recovery.json`, backup `sha256` |
| (d) supply chain security | SBOM for image and source; Trivy + Grype scans; Gitleaks; image and chart signing; SBOM attestation; WORM storage | `sbom-*.cdx.json`, `trivy-*.json`, `gitleaks.json`, `cosign-verify.json`, bundle `SHA256SUMS` |
| (e) security in acquisition, development and maintenance | CI pipeline for every commit; pinned tool versions; policy unit tests; digest pinning (no mutable `:latest`) | `metadata.json`, `gate-summary.json`, workflow files |
| (f) policies and procedures to assess effectiveness | Gate summary (`pass` / `blocked` / `incomplete`); required gates must all run; offline smoke tests | `gate-summary.json`, `tests/smoke.sh` |
| (g) basic cyber hygiene and staff training | Hardened defaults: non-root, read-only root FS, dropped capabilities, no privilege escalation, seccomp RuntimeDefault, no automounted service-account token | rendered manifests, `gate-misconfig.json`, `tests/smoke.sh` |
| (h) cryptography and encryption | SHA-256 digests and manifests; Cosign signatures and attestations; signed image reference | `SHA256SUMS`, `cosign-verify.json` |
| (i) human resources security, access control, asset management | ServiceAccount token not mounted; Pod Security Admission `restricted`; namespace isolated by IaC | rendered manifests, `bootstrap.json` |
| (j) multi-factor authentication and secured communications | **Complementary** — handled by the hosting platform/identity provider, not by this pipeline | — |

## CRA (Cyber Resilience Act) obligations supported

| CRA topic | DeployGuard control | Evidence |
|---|---|---|
| SBOM (machine-readable component list) | CycloneDX SBOM for the built image and source; attached as a signed attestation | `sbom-image.cdx.json`, `sbom-source.cdx.json`, `cosign-verify.json` |
| Vulnerability handling | Trivy image scan, Grype second opinion; severity gate; documented risk decision (OpenVEX) for every gated finding | `trivy-image.json`, `gate-vulnerabilities.json`, `risk/vex.openvex.json` |
| Security updates / remediation | Image rebuilt from a pinned base; CI on every commit; release tagging | workflow runs, `metadata.json` |
| Secure by default | Non-root, read-only root FS, dropped capabilities, digest pinning, policy gate | `policy-results.json`, `tests/smoke.sh` |
| Provenance / integrity | Image built in CI with revision/source labels and SLSA provenance (`provenance: mode=max` in the build job) | workflow run, image metadata |

## Scope and limits

- The controls cover one application (Uptime Kuma) and its deployment path; they are extendable to other charts.
- (j) MFA, secured communications and emergency communications depend on the platform and are listed as complementary.
- Supply-chain risk of upstream maintainers (governance, code review) is outside the automated pipeline; the SBOM and signature make the consumed artifact identifiable.
- NIS2 applies to organisations in scope through national law; this repository is technical evidence, not a legal compliance statement.
