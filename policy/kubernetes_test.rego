# Unit tests for kubernetes.rego. Run with: conftest verify --policy policy
package main

import rego.v1

base_container := {
	"name": "app",
	"image": "example.internal/app:1.0.0@sha256:0000000000000000000000000000000000000000000000000000000000000000",
	"securityContext": {"runAsNonRoot": true, "readOnlyRootFilesystem": true, "allowPrivilegeEscalation": false},
	"resources": {"requests": {"cpu": "10m", "memory": "16Mi"}, "limits": {"cpu": "100m", "memory": "32Mi"}},
}

deployment(c) := {
	"kind": "Deployment",
	"metadata": {"name": "t"},
	"spec": {"template": {"metadata": {}, "spec": {"containers": [c]}}},
}

test_compliant_container_passes if {
	count(deny) == 0 with input as deployment(base_container)
}

test_latest_tag_denied if {
	c := object.union(base_container, {"image": "example.internal/app:latest"})
	some msg in deny with input as deployment(c)
	contains(msg, "mutable tag ':latest'")
}

test_missing_tag_denied if {
	c := object.union(base_container, {"image": "example.internal:5000/app"})
	some msg in deny with input as deployment(c)
	contains(msg, "no tag and no digest")
}

test_tag_without_digest_needs_signature_annotation if {
	c := object.union(base_container, {"image": "example.internal/app:1.0.0"})
	some msg in deny with input as deployment(c)
	contains(msg, "not pinned by digest")
}

test_signature_annotation_accepts_tag if {
	c := object.union(base_container, {"image": "example.internal/app:1.0.0"})
	d := json.patch(deployment(c), [{
		"op": "add",
		"path": "/spec/template/metadata/annotations",
		"value": {"deployguard.io/signature-verified": "true"},
	}])
	count(deny) == 0 with input as d
}

test_missing_limits_denied if {
	c := object.union(object.remove(base_container, ["resources"]), {"resources": {"requests": {"cpu": "10m", "memory": "16Mi"}}})
	some msg in deny with input as deployment(c)
	contains(msg, "resources.limits.memory")
}

test_root_denied if {
	c := object.union(object.remove(base_container, ["securityContext"]), {"securityContext": {"runAsNonRoot": false, "readOnlyRootFilesystem": true, "allowPrivilegeEscalation": false}})
	some msg in deny with input as deployment(c)
	contains(msg, "runAsNonRoot=true")
}

test_writable_root_fs_denied if {
	c := object.union(object.remove(base_container, ["securityContext"]), {"securityContext": {"runAsNonRoot": true, "allowPrivilegeEscalation": false}})
	some msg in deny with input as deployment(c)
	contains(msg, "readOnlyRootFilesystem=true")
}
