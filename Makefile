.PHONY: sync
sync:
	cd tree-sitter-snail && tree-sitter generate
	uv sync
