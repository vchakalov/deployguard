#!/usr/bin/env bash
# Scenario S1, clean bootstrap: empty cluster -> OpenTofu (namespace + Helm
# release) -> idempotency re-plan -> helm test -> live smoke test.
#
#   TARGET=kind      (default) create/reuse a local kind cluster
#   TARGET=existing  use the cluster in KUBECONFIG_FILE (k3s, managed, ...)
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TARGET="${TARGET:-kind}"
need docker kubectl helm jq
tf_bin >/dev/null
t0="$(now_s)"

case "$TARGET" in
  kind)
    need kind
    if kind get clusters 2>/dev/null | grep -qx "$CLUSTER_NAME"; then
      log "reusing kind cluster '$CLUSTER_NAME'"
      kind export kubeconfig --name "$CLUSTER_NAME" --kubeconfig "$KUBECONFIG" >/dev/null
    else
      log "creating kind cluster '$CLUSTER_NAME' (node image: ${KIND_NODE_IMAGE:-kind default})"
      kind create cluster --name "$CLUSTER_NAME" --kubeconfig "$KUBECONFIG" --wait 180s \
        ${KIND_NODE_IMAGE:+--image "$KIND_NODE_IMAGE"}
    fi
    ;;
  existing)
    [[ -n "${KUBECONFIG_FILE:-}" && -f "$KUBECONFIG_FILE" ]] || die "TARGET=existing needs KUBECONFIG_FILE=<path>"
    ;;
  *) die "unknown TARGET '$TARGET' (kind|existing)" ;;
esac

kubectl version -o json 2>/dev/null | jq -r '"cluster: Kubernetes \(.serverVersion.gitVersion) on \(.serverVersion.platform)"' >&2
t_cluster="$(now_s)"

log "OpenTofu/Terraform ($(tf_bin)): init, workspace '$TARGET', apply"
tf init -input=false >/dev/null
tf workspace select -or-create "$TARGET" >/dev/null
set_tf_vars
tf apply -input=false -auto-approve -lock-timeout=60s "${TF_VARS[@]}" >"$WORK/apply.txt" 2>&1 \
  || { tail -40 "$WORK/apply.txt" >&2; die "apply failed (full log: .work/apply.txt)"; }
grep -E '^Apply complete' "$WORK/apply.txt" >&2 || true
t_apply="$(now_s)"

tf_idempotent

log "helm test (in-cluster HTTP check from a restricted pod)"
helm test "$RELEASE" -n "$NAMESPACE" --timeout 180s >"$WORK/helm-test.txt" 2>&1 \
  || { cat "$WORK/helm-test.txt" >&2; die "helm test failed"; }
ok "helm test passed"

"$ROOT/tests/smoke.sh" live
t_end="$(now_s)"

write_report bootstrap "$(jq -n \
  --arg image "$IMAGE" --arg tf "$(tf_bin)" \
  --argjson cluster "$((t_cluster - t0))" --argjson apply "$((t_apply - t_cluster))" --argjson total "$((t_end - t0))" \
  --argjson revision "$(helm status "$RELEASE" -n "$NAMESPACE" -o json | jq .version)" \
  '{scenario:"S1 clean bootstrap", result:"pass", image:$image, iac_tool:$tf, helm_revision:$revision,
    seconds:{cluster:$cluster, apply:$apply, total:$total}}')"
ok "S1 clean bootstrap finished in $((t_end - t0))s (target: $TARGET)"
log "open the UI: kubectl --kubeconfig $KUBECONFIG -n $NAMESPACE port-forward svc/$RELEASE 3001:3001"
