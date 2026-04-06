# Makefile
# Top-level convenience targets for infrastructure operations.
# Run from the repo root.

.PHONY: db-new db-provision help

## db-new: Interactively create a new databases/<service>.yaml inventory file.
db-new:
	@bash scripts/db-new.sh

## db-provision: Idempotently provision databases and users for all databases/*.yaml files.
##               Safe to run multiple times — already-provisioned roles are skipped.
db-provision:
	@bash scripts/db-provision.sh

## help: Show this help message.
help:
	@echo ""
	@echo "Available targets:"
	@grep -E '^## ' Makefile | sed 's/^## /  /'
	@echo ""