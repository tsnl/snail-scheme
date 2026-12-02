.DEFAULT_GOAL := default

.PHONY: default sync tree-sitter-snail check format wheel

default: sync check

# Builds
#

sync: tree-sitter-snail
	uv sync --reinstall-package tree-sitter-snail

tree-sitter-snail:
	cd tree-sitter-snail && tree-sitter generate

# Wheel
#

wheel: sync
	uv build --wheel

# Development
#

check: sync
	uv run --locked ruff check .
	uv run --locked ruff format --check .
	uv run --locked basedpyright

format:
	uv run --locked ruff format .
