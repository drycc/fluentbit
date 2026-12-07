SHORT_NAME ?= fluentbit
BUILD_TAG ?= git-$(shell git rev-parse --short HEAD)
BUILD_DATE := $(shell date --rfc-3339=ns | tr " " T)
DRYCC_REGISTRY ?= ${DEV_REGISTRY}
IMAGE_PREFIX ?= drycc
PLATFORM ?= linux/amd64,linux/arm64
REPO_PATH := github.com/drycc/${SHORT_NAME}
DEV_ENV_BUILD = go build -ldflags "-X 'main.Revision=$(BUILD_TAG)' -X 'main.BuildDate=$(BUILD_DATE)'" -buildmode=c-shared -o _dist/out_quickwit.so plugin/out_quickwit.go
DEV_ENV_IMAGE := ${DEV_REGISTRY}/drycc/go-dev
DEV_ENV_WORK_DIR := /opt/drycc/go/src/${REPO_PATH}
DEV_ENV_PREFIX := podman run --rm -v ${CURDIR}:${DEV_ENV_WORK_DIR} -w ${DEV_ENV_WORK_DIR}
SHELL_SCRIPTS = $(wildcard _tests/*.sh)

include versioning.mk


build: podman-build
push: podman-push

check-podman:
	@if [ -z $$(which podman) ]; then \
	  echo "Missing podman client which is required for development"; \
	  exit 2; \
	fi

bootstrap: check-podman
	$(DEV_ENV_PREFIX) $(DEV_ENV_IMAGE) go mod vendor

build-binary: check-podman
	$(DEV_ENV_PREFIX) $(DEV_ENV_IMAGE) $(DEV_ENV_BUILD)

podman-build: check-podman
	podman build --build-arg CODENAME=${CODENAME} --build-arg DEV_REGISTRY=${DEV_REGISTRY} --build-arg BUILD_TAG=${BUILD_TAG} --build-arg BUILD_DATE=${BUILD_DATE} -t ${IMAGE} .
	podman tag ${IMAGE} ${MUTABLE_IMAGE}

test: test-style test-unit

test-style: check-podman
	$(DEV_ENV_PREFIX) $(DEV_ENV_IMAGE) make style-check

test-unit: check-podman
	$(DEV_ENV_PREFIX) $(DEV_ENV_IMAGE) go test --race ./...

style-check:
	gofmt -l -w -s plugin
	go vet plugin
	shellcheck $(SHELL_SCRIPTS)
	lint

test-chart: _tests/test_chart.sh
	_tests/test_chart.sh

test-e2e-unit:
	bash _tests/test_e2e_lib.sh

test-e2e: _tests/fluentbit-e2e.sh _tests/e2e_lib.sh
	PROFILE=core _tests/fluentbit-e2e.sh

test-e2e-extended: _tests/fluentbit-e2e.sh _tests/e2e_lib.sh
	PROFILE=extended _tests/fluentbit-e2e.sh

clean:
	rm -rf _dist

.PHONY: build push check-podman bootstrap build-binary podman-build test test-style test-unit test-chart test-e2e-unit test-e2e test-e2e-extended clean
