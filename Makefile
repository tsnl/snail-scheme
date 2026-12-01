# The checks a change must pass, in order. They need the pinned tools:
#
#     nix-shell shell.nix --run 'make check'

GRAMMAR := crates/tree-sitter-resin
GENERATED := target/grammar-generated

.PHONY: check
check:
	cargo fmt --all -- --check
	cargo clippy --workspace --all-targets -- -D warnings
	cargo test --workspace
	cd $(GRAMMAR) && tree-sitter test
	rm -rf $(GENERATED)
	cd $(GRAMMAR) && tree-sitter generate --output $(CURDIR)/$(GENERATED)
	diff -r $(GENERATED) $(GRAMMAR)/src
