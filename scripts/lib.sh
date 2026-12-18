#!/usr/bin/env bash
# Shared settings and helpers for DeployGuard scripts. Sourced, not executed.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
WORK="${DG_WORK:-$ROOT/.work}"
mkdir -p "$WORK/cache"

CLUSTER_NAME="${CLUSTER_NAME:-deployguard}"
NAMESPACE="${NAMESPACE:-deployguard}"
RELEASE="${RELEASE:-uptime-kuma}"
APP_SELECTOR="app.kubernetes.io/name=uptime-kuma,app.kubernetes.io/instance=$RELEASE"
export KUBECONFIG="${KUBECONFIG_FILE:-$WORK/kubeconfig}"
# Empty kubeconfig for offline `helm template` (keeps helm quiet, touches no cluster).
OFFLINE_KUBECONFIG="$WORK/offline.kubeconfig"
[[ -f "$OFFLINE_KUBECONFIG" ]] || { : >"$OFFLINE_KUBECONFIG"; chmod 600 "$OFFLINE_KUBECONFIG"; }

# Image under test. The pipeline sets IMAGE to the digest it built and pushed.
IMAGE="${IMAGE:-docker.io/louislam/uptime-kuma:2.5.13-slim-rootless@sha256:fcd08ebd043fbd3ab05a5d58d908d64fe72d05afab67aa0616aa7e623c4bd227}"

EVIDENCE_DIR="${DG_EVIDENCE_DIR:-$ROOT/evidence/current}"
VEX_FILE="${DG_VEX_FILE:-$ROOT/risk/vex.openvex.json}"

# Pinned tool versions. Used as containers when Docker is available, so local
# runs and CI runs use exactly the same scanner versions. DG_TOOLS=local forces
# binaries from PATH (e.g. GitLab jobs that run inside the tool's own image).
SYFT_IMAGE="docker.io/anchore/syft:v1.58.0"
TRIVY_IMAGE="docker.io/aquasec/trivy:0.77.0"
GRYPE_IMAGE="docker.io/anchore/grype:v0.124.0"
GITLEAKS_IMAGE="ghcr.io/gitleaks/gitleaks:v8.30.1"
CONFTEST_IMAGE="docker.io/openpolicyagent/conftest:v0.71.1"
COSIGN_IMAGE="ghcr.io/sigstore/cosign/cosign:v3.1.7"
AWSCLI_IMAGE="docker.io/amazon/aws-cli:2.27.50"

log()  { printf '\033[1;34m[deployguard]\033[0m %s\n' "$*" >&2; }
ok()   { printf '\033[1;32m[  PASS  ]\033[0m %s\n' "$*" >&2; }
warn() { printf '\033[1;33m[  WARN  ]\033[0m %s\n' "$*" >&2; }
fail() { printf '\033[1;31m[  FAIL  ]\033[0m %s\n' "$*" >&2; }
die()  { fail "$*"; exit 1; }
have() { command -v "$1" >/dev/null 2>&1; }

need() {
  local missing=()
  for t in "$@"; do have "$t" || missing+=("$t"); done
  ((${#missing[@]} == 0)) || die "missing required tools: ${missing[*]} (see README, Prerequisites)"
}

tool_image() {
  case "$1" in
    syft) echo "$SYFT_IMAGE" ;;
    trivy) echo "$TRIVY_IMAGE" ;;
    grype) echo "$GRYPE_IMAGE" ;;
    gitleaks) echo "$GITLEAKS_IMAGE" ;;
    conftest) echo "$CONFTEST_IMAGE" ;;
    cosign) echo "$COSIGN_IMAGE" ;;
    aws) echo "$AWSCLI_IMAGE" ;;
    *) return 1 ;;
  esac
}

# run_tool <tool> <args...>
# Runs the pinned container (repo mounted at the same absolute path, so paths in
# arguments work unchanged), or the local binary when DG_TOOLS=local / no Docker.
run_tool() {
  local name="$1"; shift
  local mode="${DG_TOOLS:-auto}"
  if [[ "$mode" == local ]] || { [[ "$mode" == auto ]] && ! have docker; }; then
    have "$name" || die "$name not found on PATH and Docker is not available"
    "$name" "$@"
    return
  fi
  local img; img="$(tool_image "$name")" || die "no pinned image for $name"
  mkdir -p "$WORK/cache/tmp"; chmod 1777 "$WORK/cache/tmp"
  local args=(run --rm -i -v "$ROOT:$ROOT" -w "$PWD"
    -v "$WORK/cache:/cache" -e XDG_CACHE_HOME=/cache -e TMPDIR=/cache/tmp -e HOME=/tmp)
  [[ -S /var/run/docker.sock ]] && args+=(-v /var/run/docker.sock:/var/run/docker.sock)
  if [[ "$(uname -s)" == Linux ]]; then
    args+=(--user "$(id -u):$(id -g)")
    [[ -S /var/run/docker.sock ]] && args+=(--group-add "$(stat -c %g /var/run/docker.sock)")
  fi
  # Pass through only the variables a tool needs (no blanket env forwarding).
  local v
  for v in COSIGN_PASSWORD COSIGN_EXPERIMENTAL SIGSTORE_ID_TOKEN ACTIONS_ID_TOKEN_REQUEST_URL \
           ACTIONS_ID_TOKEN_REQUEST_TOKEN AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY AWS_SESSION_TOKEN \
           AWS_DEFAULT_REGION AWS_REGION GITHUB_ACTIONS GITLAB_CI CI_SERVER_URL; do
    [[ -n "${!v:-}" ]] && args+=(-e "$v")
  done
  [[ -n "${DG_DOCKER_NETWORK:-}" ]] && args+=(--network "$DG_DOCKER_NETWORK")
  # DG_REGISTRY_AUTH=1 (CI): share the registry login of the job with the tool
  # container, read-only. Copy it to a world-readable file inside the workspace
  # because scan containers often run as non-root and cannot read ~/.docker.
  local cfg="${DOCKER_CONFIG:-$HOME/.docker}"
  if [[ "${DG_REGISTRY_AUTH:-0}" == 1 && -f "$cfg/config.json" ]]; then
    mkdir -p "$WORK/cache/docker-config"
    cp "$cfg/config.json" "$WORK/cache/docker-config/config.json"
    chmod 644 "$WORK/cache/docker-config/config.json"
    args+=(-v "$WORK/cache/docker-config:/dockercfg:ro" -e DOCKER_CONFIG=/dockercfg)
  fi
  docker "${args[@]}" "$img" "$@"
}

split_image() { # sets IMG_REPO IMG_TAG IMG_DIGEST from $IMAGE
  local ref="$IMAGE"
  IMG_DIGEST=""; IMG_TAG=""
  if [[ "$ref" == *@* ]]; then IMG_DIGEST="${ref#*@}"; ref="${ref%@*}"; fi
  local last="${ref##*/}"
  if [[ "$last" == *:* ]]; then IMG_TAG="${last##*:}"; ref="${ref%:*}"; fi
  IMG_REPO="$ref"
}

# OpenTofu preferred, Terraform accepted (same HCL, both >= 1.6).
tf_bin() {
  if [[ -n "${TF_BIN:-}" ]]; then echo "$TF_BIN"
  elif have tofu; then echo tofu
  elif have terraform; then echo terraform
  else die "neither tofu nor terraform found"; fi
}

# tf <args...> inside infra/, on the workspace of the current TARGET.
tf() { (cd "$ROOT/infra" && "$(tf_bin)" "$@"); }

set_tf_vars() { # sets the TF_VARS array (bash 3.2 compatible, no mapfile)
  split_image
  TF_VARS=(-var "kubeconfig_path=$KUBECONFIG" -var "namespace=$NAMESPACE" -var "release_name=$RELEASE"
    -var "image_repository=$IMG_REPO" -var "image_tag=$IMG_TAG" -var "image_digest=$IMG_DIGEST")
}

# tf_idempotent: `plan -detailed-exitcode` must report no changes (exit 0).
tf_idempotent() {
  set_tf_vars
  local rc=0
  tf plan -input=false -lock-timeout=60s -detailed-exitcode "${TF_VARS[@]}" >"$WORK/plan.txt" 2>&1 || rc=$?
  case $rc in
    0) ok "OpenTofu re-plan: 0 changes (idempotent)"; return 0 ;;
    2) fail "OpenTofu re-plan shows changes:"; grep -E '^\s*[~+-]|Plan:' "$WORK/plan.txt" >&2 || true; return 2 ;;
    *) cat "$WORK/plan.txt" >&2; die "plan failed" ;;
  esac
}

# write_report <name> <json>: deployment evidence next to the supply-chain evidence.
write_report() {
  mkdir -p "$EVIDENCE_DIR"
  jq -n --argjson r "$2" --arg target "${TARGET:-kind}" '$r + {target:$target, recorded_at:(now|todate)}' \
    >"$EVIDENCE_DIR/$1.json"
  log "report written: ${EVIDENCE_DIR#"$ROOT"/}/$1.json"
}

now_s() { date +%s; }

git_sha() { git -C "$ROOT" rev-parse --short=12 HEAD 2>/dev/null || echo "nogit"; }

# kubectl / helm always against the DeployGuard kubeconfig.
k() { kubectl -n "$NAMESPACE" "$@"; }

wait_ready() { # wait_ready [seconds]: rollout done and one Ready, non-terminating pod
  local timeout="${1:-300}"; timeout="${timeout%s}"
  k rollout status "deploy/$RELEASE" --timeout="${timeout}s" >/dev/null
  local end=$(( $(date +%s) + timeout ))
  until k get pod -l "$APP_SELECTOR" -o json | jq -e '[.items[]
      | select(.metadata.deletionTimestamp == null)
      | select(any(.status.conditions[]?; .type == "Ready" and .status == "True"))] | length == 1' >/dev/null; do
    (( $(date +%s) < end )) || die "no Ready pod for $RELEASE after ${timeout}s"
    sleep 2
  done
}
