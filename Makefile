# Developer shortcuts - run "make" to see all targets
#
# Tools (node, kubectl, helm, ...) come from mise - see .mise.toml

SHELL := /usr/bin/env bash
.SHELLFLAGS := -euo pipefail -c
.DEFAULT_GOAL := help

APPS := api web

.PHONY: help
help: ## Show this help
	@grep -hE '^[a-zA-Z0-9_-]+:.*?## ' $(MAKEFILE_LIST) | awk 'BEGIN {FS = ":.*?## "} {printf "  \033[36m%-12s\033[0m %s\n", $$1, $$2}'

.PHONY: setup
setup: ## One-time setup: tools, git hooks, application dependencies
	mise install
	mise x -- lefthook install
	@for app in $(APPS); do echo "== $$app"; npm --prefix apps/$$app ci --no-audit --no-fund; done

.PHONY: test
test: ## Unit tests of applications (known bugs are marked with test.failing)
	@for app in $(APPS); do echo "== $$app"; npm --prefix apps/$$app test; done
