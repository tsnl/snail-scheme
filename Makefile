.DEFAULT_GOAL := default

.PHONY: default sync check typecheck format

default: sync check

sync:
	cd tree-sitter-snail && tree-sitter generate
	uv sync

check: sync
	uv run --locked ruff check .
	uv run --locked ruff format --check .
	uv run --locked basedpyright

typecheck: sync
	uv run --locked basedpyright

format:
	uv run --locked ruff format .
