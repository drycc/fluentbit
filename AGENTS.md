# Drycc Fluentbit — Agent Instructions

> Component of the Drycc Workflow platform. `../workflow/AGENTS.md` defines
> the platform-wide rules — Language, commit format, design and test
> discipline, the Controller API contract, CI-injected build variables
> (DEV_REGISTRY/CODENAME), and the integration architecture — and they
> apply in full here. This file adds only the rules specific to this
> repository; update it in the same commit that changes them.

## Project

A Debian-based image for running Fluent Bit on a Kubernetes cluster, built
to send all platform log data to the quickwit component via a custom output
plugin (`plugin/out_quickwit.go`, built as a c-shared library).

## Build and Test

- `make build` / `make push` — build and push the container image.
- `make build-binary` — compile the quickwit output plugin inside go-dev.
- `make test` — `test-style` plus `test-unit` (`go test --race ./...`) in go-dev.
- `make test-chart` / `make test-e2e` / `make test-e2e-extended` — chart
  regression and kind e2e suites.

This repository is the reference implementation for CI-Injected Build
Variables (Dockerfile ARG) wiring.
