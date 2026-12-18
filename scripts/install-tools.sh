#!/usr/bin/env bash
# Install the pinned DeployGuard toolchain as binaries (Linux amd64/arm64), each
# verified against the SHA-256 checksum file published with its release.
# Used by CI jobs that cannot start tool containers (e.g. GitLab with dind).
#
#   scripts/install-tools.sh [tool...]     default: all
#   DG_BIN=/usr/local/bin                  install directory
set -euo pipefail

SYFT=1.58.0 GRYPE=0.124.0 TRIVY=0.77.0 GITLEAKS=8.30.1 CONFTEST=0.71.1 COSIGN=3.1.7
TOFU=1.13.12 HELM=3.22.2 KIND=0.29.0 KUBECTL=1.33.1

BIN="${DG_BIN:-/usr/local/bin}"
case "$(uname -m)" in
  x86_64 | amd64) A=amd64 A2=x86_64 A3=64bit A4=x64 ;;
  aarch64 | arm64) A=arm64 A2=arm64 A3=ARM64 A4=arm64 ;;
  *) echo "unsupported architecture $(uname -m)" >&2; exit 1 ;;
esac
[[ "$(uname -s)" == Linux ]] || { echo "install-tools.sh supports Linux CI runners only" >&2; exit 1; }

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
gh_dl() { echo "https://github.com/$1/releases/download/$2/$3"; }

# fetch <url> <checksum-url> <file-name-in-checksums>
fetch() {
  curl -fsSL --retry 3 -o "$TMP/$3" "$1"
  curl -fsSL --retry 3 -o "$TMP/$3.sums" "$2"
  (cd "$TMP" && grep -E "[ *]$3\$" "$3.sums" | sha256sum -c - >/dev/null) || { echo "checksum mismatch for $3" >&2; exit 1; }
}
untar() { tar -xzf "$TMP/$1" -C "$TMP" "$2" && install -m 0755 "$TMP/$2" "$BIN/${3:-$(basename "$2")}"; }

install_tool() {
  local f
  case "$1" in
    syft) f="syft_${SYFT}_linux_$A.tar.gz"
      fetch "$(gh_dl anchore/syft "v$SYFT" "$f")" "$(gh_dl anchore/syft "v$SYFT" "syft_${SYFT}_checksums.txt")" "$f"; untar "$f" syft ;;
    grype) f="grype_${GRYPE}_linux_$A.tar.gz"
      fetch "$(gh_dl anchore/grype "v$GRYPE" "$f")" "$(gh_dl anchore/grype "v$GRYPE" "grype_${GRYPE}_checksums.txt")" "$f"; untar "$f" grype ;;
    trivy) f="trivy_${TRIVY}_Linux-$A3.tar.gz"
      fetch "$(gh_dl aquasecurity/trivy "v$TRIVY" "$f")" "$(gh_dl aquasecurity/trivy "v$TRIVY" "trivy_${TRIVY}_checksums.txt")" "$f"; untar "$f" trivy ;;
    gitleaks) f="gitleaks_${GITLEAKS}_linux_$A4.tar.gz"
      fetch "$(gh_dl gitleaks/gitleaks "v$GITLEAKS" "$f")" "$(gh_dl gitleaks/gitleaks "v$GITLEAKS" "gitleaks_${GITLEAKS}_checksums.txt")" "$f"; untar "$f" gitleaks ;;
    conftest) f="conftest_${CONFTEST}_Linux_$A2.tar.gz"
      fetch "$(gh_dl open-policy-agent/conftest "v$CONFTEST" "$f")" "$(gh_dl open-policy-agent/conftest "v$CONFTEST" checksums.txt)" "$f"; untar "$f" conftest ;;
    cosign) f="cosign-linux-$A"
      fetch "$(gh_dl sigstore/cosign "v$COSIGN" "$f")" "$(gh_dl sigstore/cosign "v$COSIGN" cosign_checksums.txt)" "$f"
      install -m 0755 "$TMP/$f" "$BIN/cosign" ;;
    tofu) f="tofu_${TOFU}_linux_$A.tar.gz"
      fetch "$(gh_dl opentofu/opentofu "v$TOFU" "$f")" "$(gh_dl opentofu/opentofu "v$TOFU" "tofu_${TOFU}_SHA256SUMS")" "$f"; untar "$f" tofu ;;
    helm) f="helm-v$HELM-linux-$A.tar.gz"
      fetch "https://get.helm.sh/$f" "https://get.helm.sh/$f.sha256sum" "$f"; untar "$f" "linux-$A/helm" helm ;;
    kind) f="kind-linux-$A"
      fetch "https://kind.sigs.k8s.io/dl/v$KIND/$f" "https://kind.sigs.k8s.io/dl/v$KIND/$f.sha256sum" "$f"
      install -m 0755 "$TMP/$f" "$BIN/kind" ;;
    kubectl)
      curl -fsSL --retry 3 -o "$TMP/kubectl" "https://dl.k8s.io/release/v$KUBECTL/bin/linux/$A/kubectl"
      echo "$(curl -fsSL "https://dl.k8s.io/release/v$KUBECTL/bin/linux/$A/kubectl.sha256")  $TMP/kubectl" | sha256sum -c - >/dev/null
      install -m 0755 "$TMP/kubectl" "$BIN/kubectl" ;;
    *) echo "unknown tool $1" >&2; exit 1 ;;
  esac
  echo "installed $1 -> $BIN" >&2
}

mkdir -p "$BIN"
TOOLS=("$@")
((${#TOOLS[@]})) || TOOLS=(syft grype trivy gitleaks conftest cosign tofu helm kind kubectl)
for t in "${TOOLS[@]}"; do install_tool "$t"; done
