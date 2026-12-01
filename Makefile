.DEFAULT_GOAL := check
.PHONY: format check check-scheme test test-toolchain test-pages test-browser test-gpu bootstrap site last-mile siegework viewer splats furnace iygtw iygtw-art iygtw-motion-atlas pages

CHEZ ?= scheme
export CHEZ
NIXFMT ?= nixfmt
MDBOOK ?= mdbook
# Tree-sitter's queries under editors/zed are written in .scm files too.
SCHEME_SOURCES = '*.scm' '*.sld' '*.sls' ':(exclude)editors/zed/languages'

test: test-toolchain test-pages
	python3 -B tests/iygtw-risk.py

# Run the compiler's unit tests on Chez. The bootstrapped command line
# builds the examples, programs and applications exercised by tests/run.scm,
# which is itself a snail-scheme program.
test-toolchain: check-scheme
	./scripts/bootstrap >/dev/null
	"$(CHEZ)" --script host/chez/load.scm "$(CURDIR)" test
	./snail-scheme run --target node tests/run.scm "$(CURDIR)"

# Exercise the local Pages packer and its Worker against a staged release.
test-pages:
	node tests/pages-blobs.mjs "$(CURDIR)"

# Browser interfaces in headless Chromium: the shell's on Linux, or the
# browser CHROMIUM names. CI does not run them.
test-browser:
	node tests/browser/ui.mjs "$(CURDIR)"
	node tests/browser/ui-requests.mjs "$(CURDIR)"
	node tests/browser/gpu.mjs "$(CURDIR)"
	node tests/browser/furnace.mjs "$(CURDIR)"
	node tests/browser/static-resources.mjs "$(CURDIR)"
	node tests/browser/scene-recording.mjs "$(CURDIR)"
	node tests/browser/orthographic.mjs "$(CURDIR)"
	node tests/browser/last-mile.mjs "$(CURDIR)"
	node tests/browser/iygtw.mjs "$(CURDIR)"
	node tests/browser/iygtw-walk.mjs "$(CURDIR)"

# The GPU checks on Node, on the GPU Dawn finds (host/native/gpu.mjs), or
# on the CPU through lavapipe where there is none, as in CI (shell.nix).
test-gpu:
	node tests/gpu.mjs "$(CURDIR)"

# Rebuilds the command line from the compiler's source on Chez, then to a
# fixpoint.
bootstrap:
	rm -rf build/bootstrap
	./scripts/bootstrap

format:
	git ls-files -z $(SCHEME_SOURCES) | xargs -0 ./scripts/format-scheme --write
	$(NIXFMT) shell.nix benches/*/*.nix

check-scheme:
	git ls-files -z $(SCHEME_SOURCES) | xargs -0 ./scripts/format-scheme --check

check: check-scheme
	$(NIXFMT) --check shell.nix benches/*/*.nix

# Each application is a script, src/apps/NAME/main.scm, built into
# build/src/apps/NAME/main.
site: last-mile siegework viewer splats iygtw furnace

BLENDER ?= blender

iygtw-art:
	$(BLENDER) --background -noaudio --factory-startup --python-exit-code 1 --python src/blender/export_village.py

iygtw:
	./snail-scheme build --release --target browser src/apps/iygtw/main.scm

MOTION_DATA ?= /mnt/Data/Datasets/iygtw
ATLAS_PYTHON ?= python3
ATLAS_PORT ?= 8796

iygtw-motion-atlas:
	./snail-scheme build --target node benches/iygtw/closed-loop-walk.scm
	./snail-scheme build --target browser src/apps/iygtw/motion-browser/main.scm
	OPENBLAS_NUM_THREADS=1 NUMBA_NUM_THREADS=1 $(ATLAS_PYTHON) -B benches/iygtw/motion-browser/serve.py --dataset "$(MOTION_DATA)" --port "$(ATLAS_PORT)" --static build/src/apps/iygtw/motion-browser/main

last-mile:
	./snail-scheme build --release --target browser src/apps/last-mile/main.scm

siegework:
	./snail-scheme build --release --target browser src/apps/siegework/main.scm

viewer:
	./snail-scheme build --release --target browser src/apps/viewer/main.scm

furnace:
	./snail-scheme build --release --target browser src/apps/furnace/main.scm

splats:
	./snail-scheme build --release --target browser src/apps/splats/main.scm

# The public site in build/pages contains the book and each published
# application at play/NAME/. The glTF viewer and Splats ship no scene:
# the viewer's samples are links to where they are published, and Splats
# opens on procedural rings until given a trained scene's files.
# Train stays unpublished: its page trains on a dataset served beside it.
PAGES_APPS = last-mile siegework viewer splats iygtw furnace

pages: $(PAGES_APPS)
	$(RM) -r build/pages-input
	"$(MDBOOK)" build --dest-dir build/pages-input
	for app in $(PAGES_APPS); do \
	  mkdir -p build/pages-input/play/$$app && \
	  cp -R build/src/apps/$$app/main/. build/pages-input/play/$$app/ && \
	  test -f build/pages-input/play/$$app/main.wasm || exit 1; \
	done
	python3 host/cloudflare/pack.py build/pages-input build/pages
	test -f build/pages/index.html
	test -f build/pages/games/siegework.html
