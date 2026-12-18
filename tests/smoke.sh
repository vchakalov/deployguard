#!/usr/bin/env bash
# DeployGuard smoke tests.
#   tests/smoke.sh          offline: rendered manifests, schema, policies, scripts
#   tests/smoke.sh live     against the running release (after `make up`)
source "$(dirname "${BASH_SOURCE[0]}")/../scripts/lib.sh"

PASSED=0; FAILED=0
check() { # check "<description>" <command...>
  local desc="$1"; shift
  if "$@" >/dev/null 2>&1; then ok "$desc"; PASSED=$((PASSED + 1))
  else fail "$desc"; FAILED=$((FAILED + 1)); fi
}
not() { ! "$@"; }
render() { KUBECONFIG="$OFFLINE_KUBECONFIG" helm template t "$ROOT/chart" -n smoke "$@"; }
has() { grep -q -- "$1" "$WORK/rendered.yaml"; }

offline() {
  need helm jq
  render >"$WORK/rendered.yaml"

  check "helm lint --strict" helm lint --strict "$ROOT/chart"
  check "default render contains Deployment, Service, PVC, ServiceAccount, test Pod" \
    bash -c "for k in Deployment Service PersistentVolumeClaim ServiceAccount Pod; do grep -q \"^kind: \$k\$\" '$WORK/rendered.yaml' || exit 1; done"
  check "image pinned by digest" has 'uptime-kuma:2.5.13-slim-rootless@sha256:'
  check "no ':latest' image" not has ':latest'
  check "runAsNonRoot: true" has 'runAsNonRoot: true'
  check "readOnlyRootFilesystem: true" has 'readOnlyRootFilesystem: true'
  check "allowPrivilegeEscalation: false" has 'allowPrivilegeEscalation: false'
  check "capabilities drop ALL" has '- ALL'
  check "seccomp RuntimeDefault" has 'type: RuntimeDefault'
  check "liveness, readiness and startup probes" bash -c "grep -q livenessProbe '$WORK/rendered.yaml' && grep -q readinessProbe '$WORK/rendered.yaml' && grep -q startupProbe '$WORK/rendered.yaml'"
  check "resource limits set" has 'limits:'
  check "Recreate strategy (single-writer SQLite)" has 'type: Recreate'
  check "ingress renders when enabled" bash -c "KUBECONFIG='$OFFLINE_KUBECONFIG' helm template t '$ROOT/chart' --set ingress.enabled=true | grep -q '^kind: Ingress$'"
  check "persistence.enabled=false uses emptyDir, no PVC" \
    bash -c "out=\$(KUBECONFIG='$OFFLINE_KUBECONFIG' helm template t '$ROOT/chart' --set persistence.enabled=false); grep -q emptyDir <<<\"\$out\" && ! grep -q '^kind: PersistentVolumeClaim' <<<\"\$out\""
  check "schema rejects image.tag=latest" not render --set image.tag=latest
  check "schema rejects replicaCount=2" not render --set replicaCount=2
  check "schema rejects readOnlyRootFilesystem=false" not render --set securityContext.readOnlyRootFilesystem=false
  check "schema rejects malformed digest" not render --set image.digest=sha256:abc

  check "policy unit tests (conftest verify)" run_tool conftest verify --policy "$ROOT/policy"
  check "policy: compliant fixture passes" run_tool conftest test --policy "$ROOT/policy" "$ROOT/policy/test/pass.yaml"
  check "policy: non-compliant fixture is denied" not run_tool conftest test --policy "$ROOT/policy" "$ROOT/policy/test/fail.yaml"
  check "policy: default chart render passes" run_tool conftest test --policy "$ROOT/policy" "$WORK/rendered.yaml"
  check "policy: tag-only image without signature annotation is denied" \
    bash -c "KUBECONFIG='$OFFLINE_KUBECONFIG' helm template t '$ROOT/chart' --set image.digest= > '$WORK/tag-only.yaml'; ! (source '$ROOT/scripts/lib.sh'; run_tool conftest test --policy '$ROOT/policy' '$WORK/tag-only.yaml')"
  check "policy: tag-only image with signatureVerified=true passes" \
    bash -c "KUBECONFIG='$OFFLINE_KUBECONFIG' helm template t '$ROOT/chart' --set image.digest= --set signatureVerified=true > '$WORK/tag-signed.yaml'; source '$ROOT/scripts/lib.sh'; run_tool conftest test --policy '$ROOT/policy' '$WORK/tag-signed.yaml'"

  check "VEX file is valid OpenVEX with statements" jq -e '.["@context"] and (.statements | length > 0)' "$ROOT/risk/vex.openvex.json"
  local s
  for s in "$ROOT"/scripts/*.sh "$ROOT"/tests/*.sh; do check "bash -n ${s#"$ROOT"/}" bash -n "$s"; done
  check "terraform/tofu fmt -check" tf fmt -check -recursive
}

live() {
  need kubectl jq curl
  local pod; pod="$(k get pod -l "$APP_SELECTOR" --field-selector=status.phase=Running -o jsonpath='{.items[0].metadata.name}')"
  check "namespace enforces Pod Security 'restricted'" \
    bash -c "[[ \$(kubectl get ns '$NAMESPACE' -o jsonpath='{.metadata.labels.pod-security\\.kubernetes\\.io/enforce}') == restricted ]]"
  check "pod $pod is Ready" k wait --for=condition=Ready "pod/$pod" --timeout=120s
  check "pod runs as uid 1000" bash -c "[[ \$(kubectl -n '$NAMESPACE' exec '$pod' -- id -u) == 1000 ]]"
  check "root filesystem is read-only" not k exec "$pod" -- sh -c 'touch /app/write-test'
  check "data volume is writable" k exec "$pod" -- sh -c 'touch /app/data/.write-test && rm /app/data/.write-test'
  check "no service-account token mounted" not k exec "$pod" -- test -e /var/run/secrets/kubernetes.io/serviceaccount/token

  local port=$((20000 + RANDOM % 20000))
  k port-forward "svc/$RELEASE" "$port:3001" >"$WORK/port-forward.log" 2>&1 &
  local pf=$!
  local i
  for i in $(seq 1 30); do curl -fsS "http://127.0.0.1:$port/api/entry-page" >/dev/null 2>&1 && break; sleep 1; done
  check "HTTP /api/entry-page returns JSON via Service" \
    bash -c "curl -fsS 'http://127.0.0.1:$port/api/entry-page' | jq -e '.type == \"entryPage\"'"
  check "HTTP / responds (UI redirect)" bash -c "curl -s -o /dev/null -w '%{http_code}' 'http://127.0.0.1:$port/' | grep -Eq '^(200|302)$'"
  kill "$pf" 2>/dev/null || true
}

MODE="${1:-offline}"
case "$MODE" in
  offline) offline ;;
  live) live ;;
  *) die "usage: $0 [offline|live]" ;;
esac
log "smoke ($MODE): $PASSED passed, $FAILED failed"
((FAILED == 0))
