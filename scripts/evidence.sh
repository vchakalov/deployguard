#!/usr/bin/env bash
# DeployGuard supply-chain steps. Both CI pipelines and the local demo call
# these same subcommands, so every environment runs identical checks.
#
#   scripts/evidence.sh sbom|scan|gate|secrets|policy|sign|bundle|upload|all|vex-draft
#
# Environment:
#   IMAGE               image to analyse, ideally repo:tag@sha256:... (see lib.sh)
#   DG_EVIDENCE_DIR     output directory (default evidence/current)
#   DG_GATE_MODE        enforce (default) | report  - report never fails the step
#   DG_VULN_SEVERITY    severities gated without a risk decision (default CRITICAL)
#   DG_SKIP_GRYPE=1     skip the Grype second-opinion scan
#   COSIGN_KEY          key file for key-based signing; unset = keyless (OIDC, CI)
#   DG_S3_BUCKET ...    see `upload` below
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

GATE_MODE="${DG_GATE_MODE:-enforce}"
VULN_SEVERITY="${DG_VULN_SEVERITY:-CRITICAL}"
E="$EVIDENCE_DIR"
mkdir -p "$E"

# write_gate <name> <pass|blocked> <json-details>
write_gate() {
  jq -n --arg gate "$1" --arg result "$2" --arg mode "$GATE_MODE" --argjson details "$3" \
    '{gate:$gate, result:$result, mode:$mode, evaluated_at:(now|todate), details:$details}' >"$E/gate-$1.json"
  if [[ "$2" == pass ]]; then ok "gate $1: pass"; return 0; fi
  fail "gate $1: BLOCKED (details: ${E#"$ROOT"/}/gate-$1.json)"
  [[ "$GATE_MODE" == report ]] && { warn "DG_GATE_MODE=report: not failing the step"; return 0; }
  return 1
}

cmd_sbom() {
  log "SBOM (CycloneDX, Syft) for image $IMAGE"
  if ! run_tool syft scan "registry:$IMAGE" -q -o "cyclonedx-json=$E/sbom-image.cdx.json"; then
    # Some registries/credential helpers are not readable from inside the tool
    # container. Fall back to saving the image with the host Docker daemon and
    # scanning the archive (same bytes, same digest).
    have docker || die "syft could not read the registry and Docker is not available"
    log "registry scan failed; pulling image and scanning the saved archive"
    docker pull "$IMAGE" >&2
    docker save "$IMAGE" -o "$WORK/image.tar"
    chmod 644 "$WORK/image.tar"
    run_tool syft scan "docker-archive:$WORK/image.tar" -q -o "cyclonedx-json=$E/sbom-image.cdx.json"
    rm -f "$WORK/image.tar"
  fi
  log "SBOM (CycloneDX, Syft) for the repository source"
  run_tool syft scan "dir:$ROOT" -q --exclude './evidence/**' --exclude './.work/**' \
    --exclude './infra/.terraform/**' -o "cyclonedx-json=$E/sbom-source.cdx.json"
  local n; n="$(jq '.components | length' "$E/sbom-image.cdx.json")"
  ok "SBOM written: $n components in image (sbom-image.cdx.json)"
}

cmd_scan() {
  local rc=0
  log "Trivy: IaC / Helm / Dockerfile misconfiguration + repository vulnerabilities"
  run_tool trivy fs --quiet --scanners misconfig,vuln --format json --output "$E/trivy-fs.json" \
    --skip-dirs evidence --skip-dirs .work --skip-dirs infra/.terraform --skip-dirs policy/test "$ROOT"
  local mis; mis="$(jq '[.Results[]?.Misconfigurations[]? | select(.Status=="FAIL" and (.Severity=="HIGH" or .Severity=="CRITICAL"))
      | {id:.ID, severity:.Severity, title:.Title, target:.CauseMetadata.Resource}]' "$E/trivy-fs.json")"
  if [[ "$(jq length <<<"$mis")" == 0 ]]; then write_gate misconfig pass "$mis" || rc=1
  else jq -r '.[] | "  \(.severity) \(.id) \(.title)"' <<<"$mis" >&2; write_gate misconfig blocked "$mis" || rc=1; fi

  log "Trivy: image vulnerabilities for $IMAGE"
  run_tool trivy image --quiet --format json --output "$E/trivy-image.json" "$IMAGE"
  if [[ "${DG_SKIP_GRYPE:-0}" != 1 ]]; then
    log "Grype: second-opinion image scan"
    run_tool grype "registry:$IMAGE" -q -o json --file "$E/grype-image.json" || { warn "grype failed (non-gating)"; rm -f "$E/grype-image.json"; }
  fi
  vuln_gate || rc=1
  return $rc
}

# Findings at gated severity must be covered by a risk decision in the VEX file:
# status not_affected / fixed, or affected with an action_statement.
# under_investigation is NOT a decision.
vuln_gate() {
  local sev_json; sev_json="$(jq -cn --arg s "$VULN_SEVERITY" '$s | split(",")')"
  local findings decided
  findings="$(jq -c --argjson sev "$sev_json" '[.Results[]?.Vulnerabilities[]? | select(.Severity as $s | $sev | index($s))
      | {id:.VulnerabilityID, pkg:.PkgName, installed:.InstalledVersion, fixed:(.FixedVersion // null), severity:.Severity}]
      | unique_by(.id + .pkg)' "$E/trivy-image.json")"
  if [[ -f "$VEX_FILE" ]]; then
    decided="$(jq -c '[.statements[]? | select(.status=="not_affected" or .status=="fixed"
        or (.status=="affected" and ((.action_statement // "") | length) > 0))
        | .vulnerability.name, (.vulnerability.aliases[]?)] | unique' "$VEX_FILE")"
  else decided='[]'; fi
  local details; details="$(jq -n --argjson f "$findings" --argjson d "$decided" --arg sev "$VULN_SEVERITY" --arg vex "${VEX_FILE#"$ROOT"/}" '
      {severity_gated:$sev, vex_file:$vex, findings:($f|length),
       with_risk_decision:[ $f[] | select(.id as $i | $d | index($i)) ],
       without_risk_decision:[ $f[] | select(.id as $i | ($d | index($i)) | not) ]}')"
  local open; open="$(jq '.without_risk_decision | length' <<<"$details")"
  log "vulnerability gate: $(jq .findings <<<"$details") $VULN_SEVERITY finding(s), $open without a recorded risk decision"
  if [[ "$open" == 0 ]]; then write_gate vulnerabilities pass "$details"
  else
    jq -r '.without_risk_decision[] | "  \(.severity) \(.id) \(.pkg) \(.installed) fix=\(.fixed // "none")"' <<<"$details" >&2
    warn "record a decision with: scripts/evidence.sh vex-draft  (then review and commit risk/vex.openvex.json)"
    write_gate vulnerabilities blocked "$details"
  fi
}

cmd_secrets() {
  log "Gitleaks: committed-secret scan"
  local args=(--no-banner --redact --report-format json --report-path "$E/gitleaks.json" --exit-code 3)
  local rc=0
  if git -C "$ROOT" rev-parse --git-dir >/dev/null 2>&1; then
    run_tool gitleaks git "${args[@]}" "$ROOT" || rc=$?
  else
    run_tool gitleaks dir "${args[@]}" "$ROOT" || rc=$?
  fi
  local n; n="$(jq 'length' "$E/gitleaks.json" 2>/dev/null || echo 0)"
  if [[ $rc == 0 ]]; then write_gate secrets pass "{\"leaks\":0}"
  elif [[ $rc == 3 ]]; then write_gate secrets blocked "{\"leaks\":$n}"
  else die "gitleaks failed with exit code $rc"; fi
}

cmd_policy() {
  split_image
  log "Conftest: policy unit tests"
  run_tool conftest verify --no-color --policy "$ROOT/policy" >&2
  log "Rendering chart for image $IMAGE"
  local set=(--set "image.repository=$IMG_REPO" --set "image.tag=$IMG_TAG" --set "image.digest=$IMG_DIGEST")
  KUBECONFIG="$OFFLINE_KUBECONFIG" helm template "$RELEASE" "$ROOT/chart" -n "$NAMESPACE" "${set[@]}" >"$E/rendered-manifests.yaml"
  log "Conftest: policy gate on rendered manifests"
  local rc=0
  run_tool conftest test --no-color --output json --policy "$ROOT/policy" "$E/rendered-manifests.yaml" \
    >"$E/policy-results.json" || rc=$?
  local failures; failures="$(jq '[.[] | .failures[]?.msg]' "$E/policy-results.json")"
  if [[ $rc == 0 && "$(jq length <<<"$failures")" == 0 ]]; then
    write_gate policy pass "{\"failures\":[]}"
  else
    jq -r '.[] | "  " + .' <<<"$failures" >&2
    write_gate policy blocked "{\"failures\":$failures}"
  fi
}

cmd_sign() {
  [[ "$IMAGE" == *@sha256:* ]] || die "sign needs IMAGE pinned by digest (repo:tag@sha256:...)"
  local base=(--yes) verify=()
  if [[ -n "${COSIGN_KEY:-}" ]]; then
    log "Cosign: key-based signing of $IMAGE"
    base+=(--key "$COSIGN_KEY")
    verify=(--key "${COSIGN_PUB:-${COSIGN_KEY%.key}.pub}")
  else
    log "Cosign: keyless (Sigstore OIDC) signing of $IMAGE"
    verify=(--certificate-identity-regexp "${DG_SIGNER_IDENTITY_REGEXP:?set DG_SIGNER_IDENTITY_REGEXP}"
            --certificate-oidc-issuer "${DG_OIDC_ISSUER:?set DG_OIDC_ISSUER}")
  fi
  [[ "${DG_INSECURE_REGISTRY:-0}" == 1 ]] && { base+=(--allow-insecure-registry); verify+=(--allow-insecure-registry); }
  run_tool cosign sign "${base[@]}" "$IMAGE"
  if [[ -f "$E/sbom-image.cdx.json" ]]; then
    log "Cosign: attaching the SBOM as a signed CycloneDX attestation"
    run_tool cosign attest "${base[@]}" --type cyclonedx --predicate "$E/sbom-image.cdx.json" "$IMAGE"
  fi
  log "Cosign: verifying signature"
  run_tool cosign verify "${verify[@]}" -o json "$IMAGE" >"$E/cosign-verify.json"
  [[ -n "${COSIGN_KEY:-}" ]] && cp "${verify[1]}" "$E/cosign.pub"
  write_gate signature pass "{\"image\":\"$IMAGE\",\"verified_signatures\":$(jq length "$E/cosign-verify.json")}"
}

sha256_file() { if have sha256sum; then sha256sum "$@"; else shasum -a 256 "$@"; fi; }

cmd_bundle() {
  local run_id="${DG_RUN_ID:-$(date -u +%Y%m%dT%H%M%SZ)-$(git_sha)}"
  [[ -f "$VEX_FILE" ]] && cp "$VEX_FILE" "$E/risk-decisions.openvex.json"
  jq -n --arg run "$run_id" --arg sha "$(git -C "$ROOT" rev-parse HEAD 2>/dev/null || echo none)" \
     --arg image "$IMAGE" --arg mode "$GATE_MODE" \
     --arg ci "${GITHUB_ACTIONS:+github-actions}${GITLAB_CI:+gitlab-ci}" \
     --arg tools "syft=$SYFT_IMAGE trivy=$TRIVY_IMAGE grype=$GRYPE_IMAGE gitleaks=$GITLEAKS_IMAGE conftest=$CONFTEST_IMAGE cosign=$COSIGN_IMAGE" \
     '{run_id:$run, git_commit:$sha, image:$image, gate_mode:$mode, ci:(if $ci=="" then "local" else $ci end),
       created_at:(now|todate), tools:($tools|split(" "))}' >"$E/metadata.json"
  # Gate summary across all steps that ran.
  # Gate summary across all steps. A required gate that never ran makes the
  # run "incomplete", so a crashed job cannot turn into a silent pass.
  local required; required="$(jq -cn --arg r "${DG_REQUIRED_GATES:-misconfig vulnerabilities secrets policy}" '$r | split(" ")')"
  local gates='[]'
  ls "$E"/gate-*.json >/dev/null 2>&1 && gates="$(jq -s 'map(select(.gate != null) | {gate, result})' "$E"/gate-*.json)"
  jq -n --argjson g "$gates" --argjson req "$required" '
    ($req - ($g | map(.gate))) as $missing
    | {gates:$g, missing_required:$missing,
       result:(if any($g[]; .result=="blocked") then "blocked" elif ($missing|length) > 0 then "incomplete" else "pass" end)}' \
    >"$E/gate-summary.json"
  (cd "$E" && rm -f SHA256SUMS && sha256_file $(ls | grep -v '^SHA256SUMS$' | sort) >SHA256SUMS)
  local out="$ROOT/evidence/deployguard-evidence-$run_id.tar.gz"
  tar -C "$E" -czf "$out" .
  (cd "$(dirname "$out")" && sha256_file "$(basename "$out")" >"$(basename "$out").sha256")
  echo "$out" >"$WORK/last-bundle"
  local res; res="$(jq -r .result "$E/gate-summary.json")"
  if [[ "$res" == pass ]]; then ok "evidence bundle: ${out#"$ROOT"/} (gates: pass)"
  else warn "evidence bundle: ${out#"$ROOT"/} (gates: $res)"; fi
}

# Upload the bundle to S3-compatible storage with Object Lock (WORM) retention.
#   DG_S3_BUCKET (required, bucket created with Object Lock enabled)
#   DG_S3_ENDPOINT (optional, e.g. https://minio.example.internal), DG_S3_PREFIX
#   DG_WORM_MODE GOVERNANCE|COMPLIANCE (default GOVERNANCE), DG_WORM_DAYS (default 365)
# Credentials come only from the standard AWS_* environment variables.
cmd_upload() {
  [[ -n "${DG_S3_BUCKET:-}" ]] || { warn "DG_S3_BUCKET not set: skipping WORM upload"; return 0; }
  local bundle; bundle="$(cat "$WORK/last-bundle" 2>/dev/null)" || die "run 'bundle' first"
  local days="${DG_WORM_DAYS:-365}" mode="${DG_WORM_MODE:-GOVERNANCE}" until
  until="$(date -u -d "+$days days" +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || date -u -v+"$days"d +%Y-%m-%dT%H:%M:%SZ)"
  local prefix="${DG_S3_PREFIX:-deployguard}" ep=()
  [[ -n "${DG_S3_ENDPOINT:-}" ]] && ep=(--endpoint-url "$DG_S3_ENDPOINT")
  local f
  for f in "$bundle" "$bundle.sha256"; do
    log "WORM upload: s3://$DG_S3_BUCKET/$prefix/$(basename "$f") ($mode until $until)"
    run_tool aws ${ep[@]+"${ep[@]}"} s3api put-object --bucket "$DG_S3_BUCKET" --key "$prefix/$(basename "$f")" \
      --body "$f" --checksum-algorithm SHA256 \
      --object-lock-mode "$mode" --object-lock-retain-until-date "$until" >/dev/null
  done
  ok "bundle stored with Object Lock retention"
}

# Write risk/vex.draft.openvex.json with an under_investigation statement for each
# gated finding that has no decision yet. A human edits status + justification
# (or action_statement), merges it into risk/vex.openvex.json and commits via PR.
cmd_vex_draft() {
  [[ -f "$E/gate-vulnerabilities.json" ]] || die "run 'scan' first"
  jq --arg img "$IMAGE" '{
      "@context": "https://openvex.dev/ns/v0.2.0",
      "@id": "urn:deployguard:vex:draft",
      author: "REVIEWER NAME <role>", timestamp: (now|todate), version: 1,
      statements: [ .details.without_risk_decision[] | {
        vulnerability: {name: .id},
        products: [{"@id": $img}],
        status: "under_investigation",
        status_notes: "\(.pkg) \(.installed), fix: \(.fixed // "none"). Replace with not_affected + justification, fixed, or affected + action_statement."
      } ] }' "$E/gate-vulnerabilities.json" >"$ROOT/risk/vex.draft.openvex.json"
  ok "draft written: risk/vex.draft.openvex.json ($(jq '.statements|length' "$ROOT/risk/vex.draft.openvex.json") statements)"
}

cmd_all() {
  local rc=0
  cmd_sbom
  cmd_scan || rc=1
  cmd_secrets || rc=1
  cmd_policy || rc=1
  if [[ -n "${COSIGN_KEY:-}" || -n "${DG_SIGNER_IDENTITY_REGEXP:-}" ]]; then cmd_sign || rc=1; fi
  cmd_bundle
  cmd_upload
  return $rc
}

need jq
case "${1:-all}" in
  sbom) cmd_sbom ;;
  scan) cmd_scan ;;
  secrets) cmd_secrets ;;
  policy) need helm; cmd_policy ;;
  sign) cmd_sign ;;
  bundle) cmd_bundle ;;
  upload) cmd_upload ;;
  vex-draft) cmd_vex_draft ;;
  gate) vuln_gate ;;   # re-evaluate the vulnerability gate from an existing scan (after editing the VEX file)
  all) need helm; cmd_all ;;
  *) die "usage: $0 sbom|scan|gate|secrets|policy|sign|bundle|upload|vex-draft|all" ;;
esac
