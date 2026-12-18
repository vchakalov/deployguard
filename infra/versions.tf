terraform {
  # OpenTofu >= 1.6 or Terraform >= 1.6. No cloud-specific provider: the only
  # input is a kubeconfig, so the same code targets kind, k3s or managed clusters.
  required_version = ">= 1.6.0"

  required_providers {
    kubernetes = {
      source  = "hashicorp/kubernetes"
      version = "~> 2.36"
    }
    helm = {
      source  = "hashicorp/helm"
      version = "~> 2.17"
    }
  }

  # Local state for the demo. For shared environments configure a remote backend
  # with locking (e.g. S3-compatible bucket) via `tofu init -backend-config=...`.
}
