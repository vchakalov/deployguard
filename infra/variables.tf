variable "kubeconfig_path" {
  description = "Path to the kubeconfig of the target cluster (kind, k3s, managed Kubernetes)."
  type        = string
  default     = "~/.kube/config"
}

variable "kube_context" {
  description = "kubeconfig context to use. Empty string means the current context."
  type        = string
  default     = ""
}

variable "namespace" {
  description = "Namespace created for the application."
  type        = string
  default     = "deployguard"

  validation {
    condition     = can(regex("^[a-z0-9]([-a-z0-9]{0,61}[a-z0-9])?$", var.namespace))
    error_message = "namespace must be a valid DNS-1123 label."
  }
}

variable "pod_security_level" {
  description = "Pod Security Admission level enforced on the namespace."
  type        = string
  default     = "restricted"

  validation {
    condition     = contains(["privileged", "baseline", "restricted"], var.pod_security_level)
    error_message = "pod_security_level must be privileged, baseline or restricted."
  }
}

variable "release_name" {
  description = "Helm release name."
  type        = string
  default     = "uptime-kuma"
}

variable "chart_path" {
  description = "Local path or OCI reference of the Helm chart."
  type        = string
  default     = "../chart"
}

variable "image_repository" {
  description = "Container image repository."
  type        = string
  default     = "docker.io/louislam/uptime-kuma"
}

variable "image_tag" {
  description = "Container image tag (never 'latest')."
  type        = string
  default     = "2.5.13-slim-rootless"

  validation {
    condition     = var.image_tag != "latest"
    error_message = "The mutable 'latest' tag is not allowed."
  }
}

variable "image_digest" {
  description = "Image digest (sha256:...). Set by the pipeline to the digest it built and signed."
  type        = string
  default     = "sha256:fcd08ebd043fbd3ab05a5d58d908d64fe72d05afab67aa0616aa7e623c4bd227"

  validation {
    condition     = var.image_digest == "" || can(regex("^sha256:[a-f0-9]{64}$", var.image_digest))
    error_message = "image_digest must be empty or sha256:<64 hex chars>."
  }
}

variable "extra_values_files" {
  description = "Additional Helm values files for the target environment (storage class, ingress, ...)."
  type        = list(string)
  default     = []
}

variable "helm_timeout_seconds" {
  description = "Seconds to wait for the release to become ready before an atomic rollback."
  type        = number
  default     = 600
}
