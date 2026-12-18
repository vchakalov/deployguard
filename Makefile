# DeployGuard: one entry point for local runs and both CI systems.
SHELL := /usr/bin/env bash
.SHELLFLAGS := -euo pipefail -c
.DEFAULT_GOAL := help

TARGET   ?= kind
TF_BIN   ?= $(shell command -v tofu || command -v terraform)
PLATFORMS ?= linux/amd64,linux/arm64
BUILD_IMAGE ?= deployguard/uptime-kuma:dev
export TARGET TF_BIN

.PHONY: help lint test build up demo policy evidence drift recovery clean

help: ## Show targets
	@grep -E '^[a-z-]+:.*## ' $(MAKEFILE_LIST) | awk -F':.*## ' '{printf "  make %-10s %s\n", $$1, $$2}'

lint: ## helm lint/template, tofu fmt/validate, bash -n
	helm lint --strict chart
	helm template uptime-kuma chart >/dev/null
	cd infra && $(TF_BIN) fmt -check -recursive
	cd infra && $(TF_BIN) init -backend=false -input=false >/dev/null && $(TF_BIN) validate
	for f in scripts/*.sh tests/*.sh; do bash -n "$$f"; done
	@echo "lint: OK"

test: ## Offline smoke tests: rendered manifests, schema, policies
	tests/smoke.sh offline

build: ## Multi-arch image build (PUSH=1 pushes BUILD_IMAGE)
	docker buildx build --platform $(PLATFORMS) \
	  --build-arg REVISION=$$(git rev-parse HEAD 2>/dev/null || echo unknown) \
	  -t $(BUILD_IMAGE) $(if $(filter 1,$(PUSH)),--push,) app

up: ## S1: kind (or TARGET=existing) + OpenTofu + Helm + smoke tests
	scripts/bootstrap.sh

policy: ## Render the chart and run the Conftest/OPA gate
	scripts/evidence.sh policy

evidence: ## SBOM, scans, secret scan, policy gate, bundle (+ WORM upload if configured)
	scripts/evidence.sh all

drift: ## S4: inject drift, detect, reconcile, verify 0 changes
	scripts/drift.sh

recovery: ## S5: pod kill, failed release rollback, PVC restore
	scripts/recovery.sh

demo: lint test up evidence drift recovery ## Everything, end to end
	@echo; echo "DeployGuard demo finished. Reports and evidence: evidence/current/ and evidence/*.tar.gz"

clean: ## Delete the kind cluster and local state/evidence
	-kind delete cluster --name deployguard
	rm -rf .work evidence infra/.terraform infra/terraform.tfstate infra/terraform.tfstate.d infra/*.tfstate.backup
