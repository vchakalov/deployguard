#!/usr/bin/env bash
# Scenario S4, drift and idempotency.
#   1. baseline: live objects == manifests of the Helm release (kubectl diff)
#   2. inject drift with kubectl (scale to 0, change an env var, add a label)
#   3. detect it (kubectl diff exit code 1) and keep the diff as evidence
#   4. reconcile with a Helm upgrade of the same chart and values (three-way
#      merge restores the declared state; Argo CD selfHeal does this
#      continuously in the GitOps setup)
#   5. verify: no diff left, app healthy, OpenTofu re-plan shows 0 changes
#
#   scripts/drift.sh            full cycle
#   scripts/drift.sh check      detection only (exit 1 if drift)
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
need kubectl helm jq
mkdir -p "$EVIDENCE_DIR"

live_diff() { # exit 0 = no drift, 1 = drift
  helm get manifest "$RELEASE" -n "$NAMESPACE" >"$WORK/release-manifest.yaml"
  local rc=0
  kubectl diff -n "$NAMESPACE" -f "$WORK/release-manifest.yaml" >"$1" 2>&1 || rc=$?
  ((rc <= 1)) || { cat "$1" >&2; die "kubectl diff failed (rc=$rc)"; }
  return $rc
}

if [[ "${1:-}" == check ]]; then
  if live_diff "$EVIDENCE_DIR/drift-check.diff"; then ok "no drift"; exit 0; fi
  fail "drift detected:"; cat "$EVIDENCE_DIR/drift-check.diff" >&2; exit 1
fi

live_diff "$WORK/drift-baseline.diff" || { cat "$WORK/drift-baseline.diff" >&2; die "release already drifted before the test"; }
ok "baseline: live state matches the release manifests"

log "injecting drift: scale to 0, env TZ=Europe/Sofia, label drift=manual"
k scale "deploy/$RELEASE" --replicas=0 >/dev/null
k set env "deploy/$RELEASE" TZ=Europe/Sofia >/dev/null
k label "deploy/$RELEASE" drift=manual --overwrite >/dev/null

t0="$(now_s)"
if live_diff "$EVIDENCE_DIR/drift-detected.diff"; then die "injected drift was NOT detected"; fi
ok "drift detected ($(grep -c '^[-+] ' "$EVIDENCE_DIR/drift-detected.diff" || true) changed lines, evidence: drift-detected.diff)"

log "reconciling: helm upgrade with the same chart and stored values"
helm get values "$RELEASE" -n "$NAMESPACE" -o yaml >"$WORK/release-values.yaml"
helm upgrade "$RELEASE" "$ROOT/chart" -n "$NAMESPACE" -f "$WORK/release-values.yaml" \
  --wait --timeout 300s >/dev/null
# A label that the chart does not declare is not reverted by a three-way merge;
# remove it explicitly so the object matches Git exactly.
k label "deploy/$RELEASE" drift- >/dev/null 2>&1 || true
wait_ready 300s
t1="$(now_s)"

live_diff "$EVIDENCE_DIR/drift-after.diff" || { cat "$EVIDENCE_DIR/drift-after.diff" >&2; die "drift remains after reconcile"; }
replicas="$(k get "deploy/$RELEASE" -o jsonpath='{.spec.replicas}')"
tz="$(k get "deploy/$RELEASE" -o json | jq -r '.spec.template.spec.containers[0].env[] | select(.name=="TZ") | .value')"
[[ "$replicas" == 1 && "$tz" == UTC ]] || die "reconcile incomplete (replicas=$replicas TZ=$tz)"
ok "reconciled in $((t1 - t0))s: replicas=1, TZ=UTC, no remaining diff"

idem=pass
tf_idempotent || idem=fail

write_report drift "$(jq -n --argjson s "$((t1 - t0))" --arg idem "$idem" \
  '{scenario:"S4 drift and idempotency", result:(if $idem=="pass" then "pass" else "fail" end),
    injected:["replicas=0","env TZ=Europe/Sofia","label drift=manual"],
    detected:true, reconciled_seconds:$s, tofu_replan_zero_changes:($idem=="pass")}')"
[[ "$idem" == pass ]]
