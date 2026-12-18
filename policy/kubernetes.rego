# DeployGuard policy gate for rendered Kubernetes manifests (Conftest / OPA, Rego v1).
#
#   helm template ... | conftest test --policy policy -
#
# Every rule returns a message that names the object and the container, so a
# blocked pipeline run says exactly what to fix.
package main

import rego.v1

workload_kinds := {"Deployment", "StatefulSet", "DaemonSet", "ReplicaSet", "Job"}

# Pod spec and pod metadata for every supported kind.
pod_spec := input.spec.template.spec if workload_kinds[input.kind]

pod_spec := input.spec.jobTemplate.spec.template.spec if input.kind == "CronJob"

pod_spec := input.spec if input.kind == "Pod"

pod_meta := input.spec.template.metadata if workload_kinds[input.kind]

pod_meta := input.spec.jobTemplate.spec.template.metadata if input.kind == "CronJob"

pod_meta := input.metadata if input.kind == "Pod"

containers contains c if some c in pod_spec.containers

containers contains c if some c in pod_spec.initContainers

obj := sprintf("%s/%s", [input.kind, input.metadata.name])

# ---------------------------------------------------------------- image tags

has_digest(image) if contains(image, "@sha256:")

# Tag = text after the last ":" that is not part of a registry host:port.
image_tag(image) := tag if {
	not has_digest(image)
	parts := split(image, "/")
	last := parts[count(parts) - 1]
	contains(last, ":")
	tag := split(last, ":")[1]
}

deny contains msg if {
	some c in containers
	image_tag(c.image) == "latest"
	msg := sprintf("%s: container %q uses the mutable tag ':latest' (%s)", [obj, c.name, c.image])
}

deny contains msg if {
	some c in containers
	not has_digest(c.image)
	not image_tag(c.image)
	msg := sprintf("%s: container %q has no tag and no digest, which resolves to ':latest' (%s)", [obj, c.name, c.image])
}

# ------------------------------------------------- digest or verified signature

signature_verified if pod_meta.annotations["deployguard.io/signature-verified"] == "true"

deny contains msg if {
	some c in containers
	not has_digest(c.image)
	not signature_verified
	msg := sprintf("%s: container %q image is not pinned by digest and the pod lacks annotation deployguard.io/signature-verified=true (%s)", [obj, c.name, c.image])
}

# ------------------------------------------------------- requests and limits

required_resources := [["requests", "cpu"], ["requests", "memory"], ["limits", "cpu"], ["limits", "memory"]]

deny contains msg if {
	some c in containers
	some r in required_resources
	not c.resources[r[0]][r[1]]
	msg := sprintf("%s: container %q must set resources.%s.%s", [obj, c.name, r[0], r[1]])
}

# ------------------------------------------------------------------ non-root

run_as_non_root(c) if c.securityContext.runAsNonRoot == true

run_as_non_root(c) if {
	not c.securityContext.runAsNonRoot == false
	pod_spec.securityContext.runAsNonRoot == true
}

deny contains msg if {
	some c in containers
	not run_as_non_root(c)
	msg := sprintf("%s: container %q must run with runAsNonRoot=true (container or pod securityContext)", [obj, c.name])
}

deny contains msg if {
	some c in containers
	c.securityContext.runAsUser == 0
	msg := sprintf("%s: container %q sets runAsUser=0 (root)", [obj, c.name])
}

deny contains msg if {
	pod_spec.securityContext.runAsUser == 0
	msg := sprintf("%s: pod securityContext sets runAsUser=0 (root)", [obj])
}

# ------------------------------------------------------ read-only root FS

deny contains msg if {
	some c in containers
	not c.securityContext.readOnlyRootFilesystem == true
	msg := sprintf("%s: container %q must set securityContext.readOnlyRootFilesystem=true", [obj, c.name])
}

# ---------------------------------------------------- privilege escalation

deny contains msg if {
	some c in containers
	c.securityContext.privileged == true
	msg := sprintf("%s: container %q is privileged", [obj, c.name])
}

deny contains msg if {
	some c in containers
	not c.securityContext.allowPrivilegeEscalation == false
	msg := sprintf("%s: container %q must set securityContext.allowPrivilegeEscalation=false", [obj, c.name])
}
