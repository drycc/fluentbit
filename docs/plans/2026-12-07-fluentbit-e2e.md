# Fluentbit Component E2E Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Add a fluentbit-owned kind E2E suite that builds the real image, installs the real chart against a recording in-cluster ingest sink, and verifies per-namespace index naming, RFC3339 timestamps, and continued shipping across config changes and pod replacement.

**Architecture:** A bash orchestrator plus a shared library mirroring the Registry/Quickwit `_tests/` convention. A single fixed namespace `drycc-fluentbit` holds the chart and a Python stdlib HTTP sink named `drycc-quickwit-indexer:7280`; probe pods in other namespaces produce container logs. Assertions read the sink's recorded HTTP requests and Kubernetes state, never fluent-bit log text.

**Tech Stack:** Bash, podman, kind, kubectl, Helm, Python 3 stdlib, fluent-bit 5.1.5, Woodpecker.

**Spec:** `docs/specs/2026-12-07-fluentbit-e2e-design.md`

## Global Constraints

- Build from the current commit with `make podman-build DRYCC_REGISTRY=registry.drycc.dev VERSION=$VERSION CODENAME=${CODENAME:-trixie}`; the image is `registry.drycc.dev/drycc/fluentbit:$VERSION`.
- `DRYCC_REGISTRY=registry.drycc.dev` must be passed explicitly; it also matches the chart's `imageRegistry`/`imageOrg` defaults.
- Preload the built image and `registry.drycc.dev/drycc/python-dev:latest`; every pod uses `imagePullPolicy: IfNotPresent`.
- Fixed release namespace `drycc-fluentbit`; the sink Service must be `drycc-quickwit-indexer` on port `7280` in that namespace.
- Core profile is `install → ship → routing`; extended appends `prefix → restart`.
- Every pass/fail assertion comes from the sink's recorded HTTP requests, Kubernetes status, or pod file/content checks — never `kubectl logs`.
- Bounded condition waits only; no fixed sleeps for propagation.
- Cleanup deletes only this run's cluster; never `kind delete clusters`; preserve an inherited `KUBECONFIG` outside `$E2E_TMP`.
- The E2E workflow declares `depends_on: [{name: test-linux, optional: true}]` so it runs on PRs where `test-linux` is filtered out.
- `_tests/*.sh` must be `bash -n` and `shellcheck` clean.
- English only in tracked files.

## Review Focus

- **Plugin not loaded under fluent-bit 5.1.5:** the DaemonSet starts but never ingests. The `install` scenario must assert the `.so` exists and `fluent-bit --version` runs, and `ship` must fail when nothing reaches the sink.
- **Namespace template baked by Helm:** all logs land in one index. The `routing` scenario must assert two distinct index paths with no cross-contamination.
- **Missing or wrong timestamp:** the plugin must add `timestamp` in RFC3339 via `Json_Date_Format rfc3399`. `ship` parses and validates it.
- **DaemonSet/hostPath scheduling:** no logs are tailed. `install` asserts the DaemonSet is Ready and the pod sees `/opt/drycc/fluent-bit/lib/out_quickwit.so`; `ship` fails if no request arrives.
- **Cleanup or CI ownership:** a run deletes a foreign cluster, or core E2E is silently skipped on PRs. Fake-binary tests pin cleanup ownership, and the workflow YAML pins the optional dependency.

---

### Task 1: Harness Skeleton, Preflight, and Kind Lifecycle

**Files:**
- Create: `_tests/fluentbit-e2e.sh`
- Create: `_tests/e2e_lib.sh`
- Create: `_tests/test_e2e_lib.sh`

**Interfaces:**
- Consumes: nothing.
- Produces:
  - `FLUENTBIT_NAMESPACE=drycc-fluentbit`, `PYTHON_DEV_IMAGE=registry.drycc.dev/drycc/python-dev:latest`
  - `log MSG`, `warn MSG`, `fail MSG`, `require_cmd CMD...`
  - `wait_for TIMEOUT_SECONDS CMD...`
  - `e2e_cluster_name` → `drycc-fluentbit-e2e-dev` when `E2E_REUSE=1`, else `drycc-fluentbit-e2e-<pid>-<epoch>`
  - `check_podman_prerequisites`
  - `setup_kind` (records kind/helm/podman/kubectl versions; accepts helm v3/v4)
  - `prepare_environment`, `dump_diagnostics`, `cleanup`
  - Orchestrator: `PROFILE=core|extended`, `--list`, `--only <scenario>`, `--help`; unknown scenario exits 2.

- [ ] **Step 1: Write the failing fake-binary tests in `_tests/test_e2e_lib.sh`**

The file defines a fake-tool directory with `kind`, `kubectl`, `helm`, `podman` executables that append invocations to `$FAKE_LOG`, then runs:

```bash
test_cluster_name_reuse()      # E2E_REUSE=1 -> drycc-fluentbit-e2e-dev
test_cluster_name_unique()     # contains "$$" pid and is not the -dev name
test_missing_tool_fails()      # PATH without kind -> nonzero, message names kind
test_helm_v3_accepted()        # fake "v3.22.1" passes setup_kind preflight
test_helm_v4_accepted()        # fake "v4.2.0" passes
test_helm_v2_rejected()        # fake "v2.17.0" fails with "helm v3 or v4 required"
test_cleanup_preserves_inherited_kubeconfig()
test_cleanup_never_blanket_deletes()  # recorded kind args never "delete clusters"
test_list_core()               # --list prints install, ship, routing
test_list_extended()           # --list PROFILE=extended appends prefix, restart
test_unknown_only_exit_2()
```

Each test prints `ok - <name>` or `not ok - <name>` and the runner exits nonzero on any failure.

- [ ] **Step 2: Run the tests to verify they fail**

Run: `bash _tests/test_e2e_lib.sh`
Expected: FAIL because `_tests/e2e_lib.sh` and `_tests/fluentbit-e2e.sh` do not exist.

- [ ] **Step 3: Implement `_tests/e2e_lib.sh` and `_tests/fluentbit-e2e.sh`**

`e2e_lib.sh` sets `E2E_TMP=${E2E_TMP:-$(mktemp -d)}` once, implements the functions in the Interfaces block, and `cleanup` deletes only `$CLUSTER` and only a `$KUBECONFIG` under `$E2E_TMP`. `setup_kind` forces `KIND_EXPERIMENTAL_PROVIDER=podman` unless inherited and records versions. `fluentbit-e2e.sh` sources the library, exports `PROFILE E2E_REUSE E2E_KEEP E2E_ONLY`, parses `--list/--only/--help`, installs `trap 'dump_diagnostics; exit 1' ERR` and `trap cleanup EXIT`, and dispatches `scenario_<scenario with underscores>`.

- [ ] **Step 4: Run the tests to verify they pass**

Run: `bash _tests/test_e2e_lib.sh`
Expected: all `ok`, exit 0.

- [ ] **Step 5: Verify syntax and style**

Run: `bash -n _tests/*.sh && shellcheck _tests/*.sh`
Expected: no output, exit 0.

- [ ] **Step 6: Commit**

```bash
git add _tests/fluentbit-e2e.sh _tests/e2e_lib.sh _tests/test_e2e_lib.sh
git commit -m "test(fluentbit): add e2e harness skeleton"
```

---

### Task 2: Sink Fixture, Chart Install, and the `install` Scenario

**Files:**
- Create: `_tests/sink.yaml`
- Create: `_tests/values.yaml`
- Create: `_tests/test_chart.sh`
- Modify: `_tests/e2e_lib.sh`, `_tests/fluentbit-e2e.sh`, `_tests/test_e2e_lib.sh`

**Interfaces:**
- Consumes: Task 1 helpers.
- Produces:
  - `kind_load_image IMAGE`, `assert_preloaded_images REF...`
  - `build_and_load` (exports `VERSION`; builds and preloads the fluentbit image and `python-dev:latest`)
  - `ensure_namespace NS`, `install_sink`, `install_chart`, `wait_fluentbit_ready`
  - `fluentbit_pod`, `fluentbit_exec CMD...`
  - `ensure_base_install` (reuse the release when present, else full install)
  - `scenario_install` (registered in the core list)

- [ ] **Step 1: Write the failing tests**

In `_tests/test_e2e_lib.sh` add static checks on `_tests/sink.yaml`:
- Deployment `drycc-quickwit-indexer`, Service `drycc-quickwit-indexer` port `7280`, ConfigMap script mount, `emptyDir` at `/data`, readiness on `/__healthz`, `imagePullPolicy: IfNotPresent`, no Secret.
- `_tests/values.yaml` sets `flush: 1` and no `imagePullPolicy` override.

Add command-shape checks with a fake `helm`:
- `install_chart` runs `helm dependency build charts/fluentbit` first, then `helm upgrade --install fluentbit charts/fluentbit -n drycc-fluentbit --create-namespace -f _tests/values.yaml --set imageTag=<version> --set imagePullPolicy=IfNotPresent`.
- `install_chart` fails when `VERSION` is empty.

In `_tests/test_chart.sh` (helm + python3 only): render `charts/fluentbit` and assert the ConfigMap has `Base_URL http://drycc-quickwit-indexer:7280`, `Index_Name logs-{{ .kubernetes.namespace_name | default "drycc-fluentbit" }}`, `Path /opt/drycc/fluent-bit/lib/out_quickwit.so`, the init container image `registry.drycc.dev/drycc/python-dev:latest`, the `drycc-fluentbit` ServiceAccount, and no `ClusterRole`/`ClusterRoleBinding`.

- [ ] **Step 2: Run the tests to verify they fail**

Run: `bash _tests/test_e2e_lib.sh && bash _tests/test_chart.sh`
Expected: FAIL because the manifests, helpers, and scenario are missing.

- [ ] **Step 3: Implement the sink, values, helpers, and `scenario_install`**

`_tests/sink.yaml` runs `python-dev` with `args: [python3, /srv/sink.py]`, mounts the ConfigMap at `/srv` and an `emptyDir` at `/data`, and the script appends `{"path": ..., "body": ...}` JSON lines to `/data/requests.jsonl` for `POST /api/v1/*/ingest`, answers `200 {}`, and serves `GET /__healthz` with `200`.

`scenario_install` runs `build_and_load → ensure_namespace → install_sink → install_chart → wait_fluentbit_ready`, then asserts inside the pod: the `.so` exists and is non-empty, `fluent-bit --version` runs, the rendered config contains the expected `Index_Name`/`Base_URL`, the `NAMESPACE` env is present, and the fluent-bit process is running.

- [ ] **Step 4: Run the tests to verify they pass**

Run: `bash _tests/test_e2e_lib.sh && bash _tests/test_chart.sh`
Expected: all `ok`, exit 0.

- [ ] **Step 5: Live install on a fresh cluster**

Run: `PROFILE=core E2E_ONLY=install _tests/fluentbit-e2e.sh`
Expected: PASS (DaemonSet Ready, plugin and config assertions pass), then the run-owned cluster is deleted.

- [ ] **Step 6: Commit**

```bash
git add _tests/sink.yaml _tests/values.yaml _tests/test_chart.sh _tests/e2e_lib.sh _tests/fluentbit-e2e.sh _tests/test_e2e_lib.sh
git commit -m "test(fluentbit): install chart against recording ingest sink"
```

---

### Task 3: `ship` and `routing` Scenarios

**Files:**
- Create: `_tests/log-producer.yaml`
- Modify: `_tests/e2e_lib.sh`, `_tests/fluentbit-e2e.sh`, `_tests/test_e2e_lib.sh`

**Interfaces:**
- Consumes: Task 2 install helpers.
- Produces:
  - `apply_log_producer NS`, `producer_pod NS`
  - `sink_requests` (raw JSONL), `sink_has_record INDEX POD`, `sink_body_for INDEX POD`
  - `assert_ship_contract INDEX POD` (NDJSON parse: `kubernetes.namespace_name`, `kubernetes.pod_name`, RFC3339 `timestamp`, probe text)
  - `scenario_ship`, `scenario_routing` (registered in the core list)

- [ ] **Step 1: Write the failing tests**

Static checks on `_tests/log-producer.yaml`: Deployment `fluentbit-e2e-log`, label `app=fluentbit-e2e-log`, `imagePullPolicy: IfNotPresent`, prints `{"msg":"fluentbit-e2e-probe","seq":<n>}` once per second.

Sink parser tests with canned `/data/requests.jsonl` content: exact path membership, pod-name membership, and rejection of a wrong pod/index; `assert_ship_contract` rejects a missing/malformed `timestamp`.

Static wiring: `scenario_routing` applies producers to `e2e-logs` and `e2e-logs-two` and asserts `logs-e2e-logs` and `logs-e2e-logs-two`; `scenario_ship` uses `e2e-logs` and asserts no `/api/v1/logs-drycc-fluentbit/ingest` for the probe.

- [ ] **Step 2: Run the tests to verify they fail**

Run: `bash _tests/test_e2e_lib.sh`
Expected: FAIL because the producer manifest and sink helpers are missing.

- [ ] **Step 3: Implement the producer and scenarios**

`scenario_ship`: `ensure_base_install → apply_log_producer e2e-logs → wait pod Ready → bounded wait for sink_has_record logs-e2e-logs <pod> → assert_ship_contract → assert no fallback-index record`.

`scenario_routing`: `ensure_base_install → apply_log_producer e2e-logs → apply_log_producer e2e-logs-two → wait both pods → bounded waits for both index paths → assert each index contains only its own pod`.

- [ ] **Step 4: Run the tests to verify they pass**

Run: `bash _tests/test_e2e_lib.sh`
Expected: all `ok`.

- [ ] **Step 5: Live ship and routing**

Run: `E2E_REUSE=1 PROFILE=core E2E_ONLY=ship _tests/fluentbit-e2e.sh` (after a completed install, or let `ensure_base_install` install), then `E2E_ONLY=routing`.
Expected: PASS; the sink recorded `logs-e2e-logs` / `logs-e2e-logs-two` with RFC3339 timestamps.

- [ ] **Step 6: Commit**

```bash
git add _tests/log-producer.yaml _tests/e2e_lib.sh _tests/fluentbit-e2e.sh _tests/test_e2e_lib.sh
git commit -m "test(fluentbit): verify log shipping and per-namespace routing"
```

---

### Task 4: Extended `prefix` and `restart` Scenarios

**Files:**
- Modify: `_tests/e2e_lib.sh`, `_tests/fluentbit-e2e.sh`, `_tests/test_e2e_lib.sh`

**Interfaces:**
- Consumes: Tasks 2–3.
- Produces:
  - `upgrade_chart [HELM_ARGS...]` (keeps `imageTag` and `IfNotPresent`, never `--install`)
  - `restart_fluentbit` (`kubectl rollout restart daemonset/drycc-fluentbit` + wait)
  - `fluentbit_pod_uid`
  - `scenario_prefix`, `scenario_restart` (registered in the extended list)

- [ ] **Step 1: Write the failing tests**

- `upgrade_chart` command shape: `helm upgrade fluentbit charts/fluentbit -n drycc-fluentbit -f _tests/values.yaml --set imageTag=<version> --set imagePullPolicy=IfNotPresent` plus passed extra args; no `--install`.
- Static wiring: `scenario_prefix` upgrades with `--set quickwit.logIndexPrefix=app-`, restarts, applies a probe to `e2e-logs-prefix`, and asserts `app-e2e-logs-prefix`; it reverts with `-f _tests/values.yaml`.
- Static wiring: `scenario_restart` reads `fluentbit_pod_uid`, deletes pods by `app=drycc-fluentbit`, waits for a different UID, and asserts a higher `seq` for the same probe.

- [ ] **Step 2: Run the tests to verify they fail**

Run: `bash _tests/test_e2e_lib.sh`
Expected: FAIL because `upgrade_chart`/scenarios are missing.

- [ ] **Step 3: Implement the helpers and scenarios**

`scenario_prefix`: `ensure_base_install → upgrade_chart --set quickwit.logIndexPrefix=app- → restart_fluentbit → apply_log_producer e2e-logs-prefix → wait → assert sink path app-e2e-logs-prefix → upgrade_chart with -f values.yaml → restart → apply a new probe and assert logs-<ns>`.

`scenario_restart`: `ensure_base_install → apply_log_producer e2e-logs → wait for a record → capture max seq and pod UID → delete pod by label → wait new UID → bounded wait for a higher seq for the same probe`.

- [ ] **Step 4: Run the tests to verify they pass**

Run: `bash _tests/test_e2e_lib.sh`
Expected: all `ok`.

- [ ] **Step 5: Live extended scenarios**

Run: `PROFILE=extended E2E_ONLY=prefix _tests/fluentbit-e2e.sh`, then `E2E_ONLY=restart`.
Expected: PASS.

- [ ] **Step 6: Commit**

```bash
git add _tests/e2e_lib.sh _tests/fluentbit-e2e.sh _tests/test_e2e_lib.sh
git commit -m "test(fluentbit): verify index prefix and shipping across pod replacement"
```

---

### Task 5: Makefile, README, CI, and Ignore Rules

**Files:**
- Modify: `Makefile`
- Modify: `.gitignore`
- Create: `_tests/README.md`
- Create: `.woodpecker/e2e-linux.yml`
- Modify: `.woodpecker/build-linux.yml`
- Modify: `.woodpecker/chart.yaml`

**Interfaces:**
- Consumes: Tasks 1–4.
- Produces: `make test-chart`, `make test-e2e`, `make test-e2e-extended`, `make test-e2e-unit`; shellcheck covers `_tests/*.sh`; publication depends on `e2e-linux`.

- [ ] **Step 1: Add the Makefile targets and ignore rules**

```make
SHELL_SCRIPTS = $(wildcard _tests/*.sh)

test-chart: _tests/test_chart.sh
	_tests/test_chart.sh

test-e2e: _tests/fluentbit-e2e.sh _tests/e2e_lib.sh
	PROFILE=core _tests/fluentbit-e2e.sh

test-e2e-extended: _tests/fluentbit-e2e.sh _tests/e2e_lib.sh
	PROFILE=extended _tests/fluentbit-e2e.sh

test-e2e-unit:
	bash _tests/test_e2e_lib.sh
```

Add `shellcheck $(SHELL_SCRIPTS)` to `style-check` and the new targets to `.PHONY`. Add `charts/*/charts/` and `charts/*/Chart.lock` to `.gitignore`.

- [ ] **Step 2: Write the Woodpecker workflow**

`.woodpecker/e2e-linux.yml` uses `labels: type: e2e`, steps `e2e-smoke` (`make test-chart` + `PROFILE=core _tests/fluentbit-e2e.sh` on `pull_request`/`push`/`tag`/`cron`) and `e2e-extended` (`PROFILE=extended` on `push`/`tag`/`cron`), and `depends_on: [{name: test-linux, optional: true}]`. Add `e2e-linux` to `build-linux.yml`'s `depends_on` and `chart.yaml`'s `depends_on: [manifest, e2e-linux]`.

- [ ] **Step 3: Write `_tests/README.md`**

Document prerequisites, profiles, `E2E_REUSE`/`E2E_KEEP`/`E2E_ONLY`, env vars (`VERSION`, `CODENAME`, `PYTHON_DEV_IMAGE`), the sink/probe contract, failure artifacts, and the live-recorded CRI field note.

- [ ] **Step 4: Validate**

Run: `bash -n _tests/*.sh && shellcheck _tests/*.sh && bash _tests/test_e2e_lib.sh && bash _tests/test_chart.sh`
Then parse every Woodpecker YAML with `python3 -c 'import yaml,...'` and resolve each `depends_on` name against the files in `.woodpecker/`.
Expected: all pass.

- [ ] **Step 5: Commit**

```bash
git add Makefile .gitignore _tests/README.md .woodpecker/e2e-linux.yml .woodpecker/build-linux.yml .woodpecker/chart.yaml
git commit -m "ci(fluentbit): gate publication on e2e"
```

---

### Task 6: Full Verification and Evidence

**Files:**
- Modify: `docs/specs/2026-12-07-fluentbit-e2e-design.md` (status + evidence)
- Modify: `_tests/README.md` (evidence record)

- [ ] **Step 1: Run the full core profile on a fresh cluster**

Run: `PROFILE=core _tests/fluentbit-e2e.sh`
Expected: `install`, `ship`, `routing` PASS.

- [ ] **Step 2: Run the full extended profile**

Run: `PROFILE=extended _tests/fluentbit-e2e.sh`
Expected: `install`, `ship`, `routing`, `prefix`, `restart` PASS.

- [ ] **Step 3: Record evidence**

Record date, commit, runner, tools (kind/helm/podman/kubectl), image tag, per-scenario durations, and the live CRI field that carried the probe text. Set the design status to `Implemented` only if both profiles pass; otherwise `Partially implemented` with the gaps. Real E2E evidence requires these runs, not the unit tests.

- [ ] **Step 4: Commit**

```bash
git add docs/specs/2026-12-07-fluentbit-e2e-design.md _tests/README.md
git commit -m "docs(fluentbit): record e2e verification"
```