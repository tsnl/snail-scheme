.DEFAULT_GOAL := default

.PHONY: default sync tree-sitter-snail runtime check format wheel

default: sync check

# Builds
#

sync: tree-sitter-snail runtime
	uv sync

tree-sitter-snail:
	cd tree-sitter-snail && tree-sitter generate

# Type-check first; esbuild bundles and minifies each platform entry point.
runtime: node_modules/.runtime-deps
	./node_modules/.bin/tsc --project tsconfig.json
	./node_modules/.bin/esbuild src/runtime/browser.ts --bundle --minify --sourcemap --sources-content=true --format=esm --platform=browser --target=es2022 --outfile=src/snail/runtime/browser.min.js
	./node_modules/.bin/esbuild src/runtime/nodejs.ts --bundle --minify --sourcemap --sources-content=true --format=esm --platform=node --target=node22 --outfile=src/snail/runtime/nodejs.min.js

node_modules/.runtime-deps: package.json package-lock.json
	npm ci --no-audit --no-fund
	touch $@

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
