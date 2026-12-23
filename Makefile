SHELL := /bin/bash

BASE ?= /opt/gm800/fnnas/rock3c-6.18.18.img
BASE_SHA ?= 554f6670755d1720d8e0a1e9d83eccde943b4f542ac459a56acb8ad04fc85eb7
KERNEL_COMMIT ?=
KERNEL_RELEASE ?= 6.18.18-trim
DTB ?= /opt/workspace/gm800/debug/build/dtb/rk3566-gm800-6.18.dtb
MODULE_DIR ?= work/modules
PRIVATE_LOADER ?=

.PHONY: check prepare fetch build clean

check:
	bash tools/verify-public-assets.sh
	python3 -m json.tool sources.lock.json >/dev/null
	python3 -m compileall -q scripts tests 2>/dev/null || true
	git diff --check

prepare:
	bash tools/verify-public-assets.sh

fetch:
	python3 scripts/fetch-inputs.py --mode image work/base.img.gz

build:
	args=(--base "$(BASE)" --base-sha256 "$(BASE_SHA)" --kernel-release "$(KERNEL_RELEASE)" --dtb "$(DTB)" --outdir dist/firmware --workdir work/build); \
	[[ -z "$(KERNEL_COMMIT)" ]] || args+=(--kernel-commit "$(KERNEL_COMMIT)"); \
	[[ -z "$(MODULE_DIR)" ]] || args+=(--module-dir "$(MODULE_DIR)"); \
	[[ -z "$(PRIVATE_LOADER)" ]] || args+=(--private-loader "$(PRIVATE_LOADER)"); \
	sudo bash tools/build-gm800-fnnas-image.sh "$${args[@]}"

clean:
	rm -rf work dist __pycache__ scripts/__pycache__ tests/__pycache__
