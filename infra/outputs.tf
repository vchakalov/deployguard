output "namespace" {
  description = "Namespace the application runs in."
  value       = kubernetes_namespace_v1.app.metadata[0].name
}

output "release_name" {
  description = "Helm release name."
  value       = helm_release.app.name
}

output "release_status" {
  description = "Helm release status as reported by the provider."
  value       = helm_release.app.status
}

output "release_revision" {
  description = "Helm release revision."
  value       = helm_release.app.metadata[0].revision
}

output "image" {
  description = "Image reference deployed."
  value       = var.image_digest == "" ? "${var.image_repository}:${var.image_tag}" : "${var.image_repository}:${var.image_tag}@${var.image_digest}"
}

output "service_url" {
  description = "In-cluster URL of the application."
  value       = "http://${var.release_name}.${kubernetes_namespace_v1.app.metadata[0].name}.svc.cluster.local:3001"
}
