# Project checks; `make check` runs the linters, the script tests and the docker image tests (CONVENTIONS.md)
# the tests of `make docker`, every other tests/*_test.sh is a test of `make test`
# >>> mcloud-conventions
# The shared part of the Makefile of every MCloud repository (CONVENTIONS.md#makefile), synced from mcloud-conventions
SHELL := /bin/bash
VENV := .venv
export PATH := $(CURDIR)/$(VENV)/bin:$(PATH)
.DEFAULT_GOAL := help

help: ## this list
	@grep -E '^[a-z0-9-]+:.*## ' $(MAKEFILE_LIST) | sed -E 's/:.*## /\t/'

# The tools of tests/requirements-lint.txt in .venv; the hadolint-py wheel for macOS is broken, brew provides it there
$(VENV)/.installed: tests/requirements-lint.txt
	python3 -m venv $(VENV)
	@if [[ "$$(uname)" == Darwin ]]; then \
	  grep -v '^hadolint-py' tests/requirements-lint.txt > $(VENV)/requirements.txt; \
	else \
	  cp tests/requirements-lint.txt $(VENV)/requirements.txt; \
	fi
	$(VENV)/bin/pip install --quiet --disable-pip-version-check --requirement $(VENV)/requirements.txt
	@command -v hadolint > /dev/null || { echo "hadolint is missing: brew install hadolint"; exit 1; }
	touch $@
# <<< mcloud-conventions

DOCKER_TESTS := tests/image_test.sh tests/patch_test.sh tests/e2e_test.sh tests/patch_sync_test.sh

# The image (CONVENTIONS.md#makefile): `make build VERSION=<tag>`, `make push VERSION=<tag>` (docker login
# first); TARGET=appium-image adds the images plugin (tag it <version>-img), IMAGE_REPO overrides the repository
IMAGE_REPO ?= public.ecr.aws/zebrunner/appium
VERSION ?= dev
TARGET ?= appium
PLATFORMS ?= linux/amd64
# the publish job of CI (mcloud-conventions) pushes each platform by digest (PUSH_OUTPUT); no PUSH_CACHE:
# the image is a copy of its large base image
PUSH_OUTPUT ?= --tag $(IMAGE_REPO):$(VERSION) --push

.PHONY: help check lint test docker image patch e2e patch-sync release patch-build npm-locks build push

check: ## everything below, as CI runs it; every step runs, the failed ones fail the target
	@status=0; for target in lint test docker; do $(MAKE) --no-print-directory $$target || status=1; done; exit $$status

lint: $(VENV)/.installed ## the linters and the text file checks (tests/lint.sh)
	tests/lint.sh

test: ## every tests/*_test.sh but DOCKER_TESTS: stubs instead of the real tools, no docker needed
	@status=0; for t in $(filter-out $(DOCKER_TESTS),$(sort $(wildcard tests/*_test.sh))); do $$t || status=1; done; exit $$status

docker: ## DOCKER_TESTS: the image is built once, IMAGE overrides its tag and REBUILD=true rebuilds it
	@status=0; for t in $(DOCKER_TESTS); do $$t || status=1; done; exit $$status

image: ## the image build, its contents and the Appium startup (tests/image_test.sh)
	tests/image_test.sh

patch: ## the tests of the Appium patch inside the image (tests/patch_test.sh, tests/patch/*.test.mjs)
	tests/patch_test.sh

e2e: ## the device containers with a fake device: startup, health, video recording (tests/e2e_test.sh)
	tests/e2e_test.sh

patch-sync: ## the js files of the patch are the build of the patch diff (tests/patch_sync_test.sh)
	tests/patch_sync_test.sh

release: ## the pull request of a release into main: make release VERSION=<X.Y or X.Y.Z>
	tests/release.sh "$(VERSION)"

patch-build: ## rebuilds the js files of the patch from the patch diff (scripts/build-patch.sh)
	scripts/build-patch.sh

npm-locks: ## writes the npm lockfiles of the image in its base image (scripts/npm-locks.sh)
	scripts/npm-locks.sh

build: ## the image IMAGE_REPO:VERSION for linux/amd64: make build VERSION=<tag> [TARGET=appium-image]
	@[[ "$(TARGET)" =~ ^(appium|appium-image)$$ ]] || { echo "TARGET is appium or appium-image"; exit 1; }
	docker build --progress=plain --provenance=false --platform linux/amd64 --target $(TARGET) \
	  --build-arg VERSION=$(VERSION) --tag $(IMAGE_REPO):$(VERSION) .

push: ## the image IMAGE_REPO:VERSION for PLATFORMS, built by docker buildx and pushed: make push VERSION=<tag>
	@[[ "$(VERSION)" != dev ]] || { echo "make push VERSION=<tag>: the tag of the image is required"; exit 1; }
	@[[ "$(TARGET)" =~ ^(appium|appium-image)$$ ]] || { echo "TARGET is appium or appium-image"; exit 1; }
	@docker buildx inspect mcloud > /dev/null 2>&1 || docker buildx create --name mcloud --driver docker-container --driver-opt network=host > /dev/null
	docker buildx build --builder mcloud --progress=plain --provenance=false --platform $(PLATFORMS) --target $(TARGET) \
	  --build-arg VERSION=$(VERSION) $(PUSH_OUTPUT) .
