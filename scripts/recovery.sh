#!/usr/bin/env bash
# Scenario S5, failure recovery (subset that runs on a single-node cluster):
#   a) pod killed            -> Deployment self-heals
#   b) failing release       -> helm --atomic rolls back to the last good revision
#   c) persistent data lost  -> PVC deleted, recreated and restored from a
#                               backup archive, verified by SHA-256
# Node failure and Velero-based restore need a multi-node cluster with object
# storage; they are part of the full validation plan, not of this script.
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
need kubectl helm jq
mkdir -p "$EVIDENCE_DIR"

app_pod() { k get pod -l "$APP_SELECTOR" --field-selector=status.phase=Running -o jsonpath='{.items[0].metadata.name}'; }
pvc_name() { k get "deploy/$RELEASE" -o json | jq -r '.spec.template.spec.volumes[] | select(.name=="data") | .persistentVolumeClaim.claimName'; }

# Short-lived restricted pod that mounts the data PVC while the app is stopped.
helper_up() {
  k delete pod dg-data-helper --ignore-not-found --wait >/dev/null
  cat <<EOF | k apply -f - >/dev/null
apiVersion: v1
kind: Pod
metadata:
  name: dg-data-helper
  labels: {app.kubernetes.io/part-of: deployguard, deployguard.io/role: data-helper}
spec:
  restartPolicy: Never
  automountServiceAccountToken: false
  securityContext:
    runAsNonRoot: true
    runAsUser: 1000
    runAsGroup: 1000
    fsGroup: 1000
    seccompProfile: {type: RuntimeDefault}
  containers:
    - name: helper
      image: "$IMAGE"
      command: ["sleep", "900"]
      securityContext:
        allowPrivilegeEscalation: false
        readOnlyRootFilesystem: true
        capabilities: {drop: [ALL]}
      resources:
        requests: {cpu: 10m, memory: 32Mi}
        limits: {cpu: 200m, memory: 128Mi}
      volumeMounts: [{name: data, mountPath: /data}]
  volumes:
    - name: data
      persistentVolumeClaim: {claimName: $(pvc_name)}
EOF
  k wait --for=condition=Ready pod/dg-data-helper --timeout=180s >/dev/null
}
helper_down() { k delete pod dg-data-helper --ignore-not-found --wait >/dev/null; }
data_sums() { k exec dg-data-helper -- sh -c 'cd /data && sha256sum kuma.db deployguard-restore-check'; }

# --------------------------------------------------------------- a) pod kill
log "a) deleting the running pod"
t0="$(now_s)"
k delete pod "$(app_pod)" --wait=false >/dev/null
sleep 2
wait_ready 300s
t_heal=$(( $(now_s) - t0 ))
ok "a) self-healed: new pod Ready after ${t_heal}s"

# --------------------------------------------------------- b) failed release
good_rev="$(helm status "$RELEASE" -n "$NAMESPACE" -o json | jq .version)"
good_image="$(k get "deploy/$RELEASE" -o jsonpath='{.spec.template.spec.containers[0].image}')"
log "b) releasing a broken version (non-existent image digest) with --atomic"
helm get values "$RELEASE" -n "$NAMESPACE" -o yaml >"$WORK/release-values.yaml"
t0="$(now_s)"
if helm upgrade "$RELEASE" "$ROOT/chart" -n "$NAMESPACE" -f "$WORK/release-values.yaml" \
     --set image.digest="sha256:$(printf '0%.0s' $(seq 1 64))" --atomic --timeout "${BROKEN_RELEASE_TIMEOUT:-90s}" \
     >"$WORK/broken-release.txt" 2>&1; then
  die "broken release unexpectedly succeeded"
fi
wait_ready 300s
t_rollback=$(( $(now_s) - t0 ))
now_image="$(k get "deploy/$RELEASE" -o jsonpath='{.spec.template.spec.containers[0].image}')"
status="$(helm status "$RELEASE" -n "$NAMESPACE" -o json | jq -r .info.status)"
[[ "$now_image" == "$good_image" && "$status" == deployed ]] || die "rollback did not restore $good_image (now $now_image, $status)"
ok "b) failed release rolled back automatically in ${t_rollback}s (revision $good_rev image restored, status $status)"

# ------------------------------------------------------ c) data loss + restore
token="dg-$(date +%s)-$RANDOM"
log "c) writing marker token to the data volume"
k exec "$(app_pod)" -- sh -c "echo $token > /app/data/deployguard-restore-check"

log "c) stopping the app and taking a consistent backup of /app/data"
k scale "deploy/$RELEASE" --replicas=0 >/dev/null
k wait --for=delete pod -l "$APP_SELECTOR" --timeout=180s >/dev/null 2>&1 || true
helper_up
data_sums >"$WORK/sums-before.txt"
k exec dg-data-helper -- sh -c 'cd /data && tar -czf - $(ls -A)' >"$WORK/data-backup.tgz"
backup_sha="$( (sha256sum "$WORK/data-backup.tgz" 2>/dev/null || shasum -a 256 "$WORK/data-backup.tgz") | cut -d' ' -f1)"
helper_down
ok "c) backup: $(du -h "$WORK/data-backup.tgz" | cut -f1), sha256 $backup_sha"

log "c) simulating data loss: deleting the PVC"
pvc="$(pvc_name)"
k get pvc "$pvc" -o json | jq 'del(.metadata.uid, .metadata.resourceVersion, .metadata.creationTimestamp,
  .metadata.managedFields, .metadata.finalizers, .metadata.annotations["pv.kubernetes.io/bind-completed"],
  .metadata.annotations["pv.kubernetes.io/bound-by-controller"], .metadata.annotations["volume.beta.kubernetes.io/storage-provisioner"],
  .metadata.annotations["volume.kubernetes.io/storage-provisioner"], .metadata.annotations["volume.kubernetes.io/selected-node"],
  .spec.volumeName, .status)' >"$WORK/pvc.json"
t0="$(now_s)"
k delete pvc "$pvc" --wait=true --timeout=120s >/dev/null
k create -f "$WORK/pvc.json" >/dev/null
helper_up
if k exec dg-data-helper -- test -e /data/kuma.db; then die "new volume is not empty; data loss was not simulated"; fi
ok "c) new empty volume attached (data is gone)"

log "c) restoring from backup and verifying checksums"
k exec -i dg-data-helper -- tar -C /data -xzf - <"$WORK/data-backup.tgz"
data_sums >"$WORK/sums-after.txt"
helper_down
diff -u "$WORK/sums-before.txt" "$WORK/sums-after.txt" >&2 || die "restored data differs from backup"
k scale "deploy/$RELEASE" --replicas=1 >/dev/null
wait_ready 300s
t_restore=$(( $(now_s) - t0 ))
got="$(k exec "$(app_pod)" -- cat /app/data/deployguard-restore-check)"
[[ "$got" == "$token" ]] || die "marker token mismatch after restore"
ok "c) data restored and verified in ${t_restore}s (kuma.db + marker SHA-256 identical, app Ready)"

idem=pass
tf_idempotent || idem=fail

write_report recovery "$(jq -n --argjson heal "$t_heal" --argjson rb "$t_rollback" --argjson rs "$t_restore" \
  --arg sha "$backup_sha" --arg idem "$idem" --rawfile before "$WORK/sums-before.txt" '
  {scenario:"S5 failure recovery (single-node subset)", result:(if $idem=="pass" then "pass" else "fail" end),
   pod_kill:{result:"pass", seconds:$heal},
   failed_release:{result:"pass", mechanism:"helm --atomic", seconds:$rb},
   data_restore:{result:"pass", backup_sha256:$sha, verified_files:($before|split("\n")|map(select(length>0))), seconds:$rs},
   tofu_replan_zero_changes:($idem=="pass"),
   not_covered:["node failure (needs multi-node cluster)","Velero restore from object storage"]}')"
[[ "$idem" == pass ]]
