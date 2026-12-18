locals {
  kube_context = var.kube_context == "" ? null : var.kube_context

  image_values = {
    image = merge(
      { repository = var.image_repository, tag = var.image_tag },
      var.image_digest == "" ? {} : { digest = var.image_digest }
    )
  }
}

provider "kubernetes" {
  config_path    = pathexpand(var.kubeconfig_path)
  config_context = local.kube_context
}

provider "helm" {
  kubernetes {
    config_path    = pathexpand(var.kubeconfig_path)
    config_context = local.kube_context
  }
}

resource "kubernetes_namespace_v1" "app" {
  metadata {
    name = var.namespace
    labels = {
      "app.kubernetes.io/managed-by" = "opentofu"
      "app.kubernetes.io/part-of"    = "deployguard"
      # Pod Security Admission: the API server itself rejects pods that are not
      # "restricted"-compliant, independently of the Conftest gate in CI.
      "pod-security.kubernetes.io/enforce"         = var.pod_security_level
      "pod-security.kubernetes.io/enforce-version" = "latest"
      "pod-security.kubernetes.io/warn"            = var.pod_security_level
    }
  }
}

resource "helm_release" "app" {
  name      = var.release_name
  namespace = kubernetes_namespace_v1.app.metadata[0].name
  chart     = var.chart_path

  # Roll back automatically if the release does not become healthy.
  atomic          = true
  cleanup_on_fail = true
  wait            = true
  timeout         = var.helm_timeout_seconds
  max_history     = 10

  values = concat(
    [yamlencode(local.image_values)],
    [for f in var.extra_values_files : file(f)]
  )
}
