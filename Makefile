SHELL := /bin/bash

CHARTS := $(wildcard charts/*)

.PHONY: help deps-check lint kubeconform test validate

help:
	@printf "%s\n" \
		"k3s-platform — Shared Helm platform & cloud-init templates" \
		"" \
		"Targets:" \
		"  make deps-check   Verify bash, helm, kubeconform, ruby" \
		"  make lint         Run helm lint on all charts" \
		"  make kubeconform  Validate rendered manifests against Kubernetes schemas" \
		"  make test         Run all platform, project, and cloud-init tests" \
		"  make validate     Run deps-check, lint, kubeconform, and test"

deps-check:
	@set -euo pipefail; for cmd in bash helm kubeconform ruby; do \
		command -v "$$cmd" >/dev/null 2>&1 || { echo "ERROR: Missing tool: $$cmd" >&2; exit 1; }; \
	done
	@echo "All required dependencies available (bash, helm, kubeconform, ruby)."

lint:
	@set -euo pipefail; for c in $(CHARTS); do \
		if [ -f "$$c/Chart.yaml" ]; then \
			helm lint "$$c" || exit 1; \
		fi; \
	done

kubeconform:
	@set -euo pipefail; for c in $(CHARTS); do \
		if [ -f "$$c/Chart.yaml" ]; then \
			helm template "$$(basename "$$c")" "$$c" | kubeconform -strict -ignore-missing-schemas -summary || exit 1; \
		fi; \
	done

test:
	@set -euo pipefail; for t in tests/test-*.sh; do \
		if [ -f "$$t" ]; then \
			bash "$$t" || exit 1; \
		fi; \
	done

validate: deps-check lint kubeconform test
	@echo "All k3s-platform checks passed."
