# Fluentbit Component E2E Design

**Date:** 2026-12-07
**Status:** Implemented

## 1. Purpose

Add a fluentbit-owned end-to-end suite that builds the real image from the
current commit, installs the real Helm chart into a disposable kind cluster,
and proves the log-shipping contract no current test covers: the compiled
`out_quickwit` plugin is loaded by fluent-bit, container logs are tailed from
the node, the `kubernetes` filter derives pod metadata, and the plugin POSTs
NDJSON to the Quickwit ingest endpoint with the correct per-namespace index
name and an RFC3339 `timestamp`.

## 2. Why this suite exists

The repository has no tests beyond `make test` (gofmt/vet/lint). Its product is
a Go c-shared plugin compiled into a Debian image and deployed as a DaemonSet
by a Helm chart. Every failure mode is runtime and crosses the image/chart
boundary:

- The Go plugin must compile as a shared object against the image's
  fluent-bit 5.1.5 and be discovered through `plugins.conf`.
- The chart must render the `[OUTPUT]` block whose `Index_Name` is a **Go
  text/template** (`logs-{{ .kubernetes.namespace_name | default
  "<release-ns>" }}`), evaluated by the plugin per record, not by Helm.
- The DaemonSet must schedule on the kind node, mount the node's `/var/log`,
  tail `/var/log/containers/*.log`, and enrich records from the log tag
  (`Use_Tag_For_Meta true`, no RBAC).
- The plugin must POST to `{Base_URL}/api/v1/{index}/ingest` with a `timestamp`
  field in `rfc3399` form.

The Quickwit suite explicitly leaves the fluent-bit → quickwit shipping
pipeline to this repository (`../quickwit/docs/specs/2026-12-07-quickwit-e2e-design.md`,
non-goals). This suite owns that half of the pipeline.

## 3. Goals

- One command (`make test-e2e`) builds the image, starts a disposable kind
  cluster, installs a fixed in-cluster ingest sink and the fluentbit chart, and
  runs the core scenarios.
- A PR-sized core profile; an extended profile on main/tag/cron.
- Every pass/fail assertion comes from a real boundary: HTTP requests recorded
  by the sink, Kubernetes object state, and files observed inside pods — never
  fluent-bit's own log text.
- Publication is gated on the E2E result, mirroring the Registry/Quickwit
  pipelines.

## 4. Non-goals

- Quickwit itself. A real Quickwit + RustFS + PostgreSQL stack duplicates the
  Quickwit suite and makes this suite slow and coupled. The sink stands in for
  the HTTP endpoint; Quickwit proves actual indexing and search.
- The Workflow umbrella chart, multi-node clusters, and production log volume.
- Performance, soak, or HA testing.
- TLS and authentication (the plugin speaks plain HTTP in-cluster).
- Replacing or extending the existing `make test` style gate.

## 5. Anti-goals

- Mocking fluent-bit or the plugin under test. The built image and plugin are
  real; only the remote Quickwit service is a recording fixture.
- Asserting success from fluent-bit log lines. The sink's recorded request is
  the evidence.
- Fixed sleeps for propagation. Use bounded condition waits.
- Deleting clusters, namespaces, or files the run did not create.
- Publishing credentials in logs or failure output (this suite needs none).

## 6. Constraints

- `DEV_REGISTRY` and `CODENAME` are injected by Woodpecker and are required;
  the harness has no defaults for either. The image is built with
  `make podman-build DRYCC_REGISTRY=$DEV_REGISTRY VERSION=$VERSION
  CODENAME=$CODENAME`; `versioning.mk` yields
  `$DEV_REGISTRY/drycc/fluentbit:$VERSION`, and the chart install/upgrade sets
  `imageRegistry=$DEV_REGISTRY`.
- The Dockerfile takes `DEV_REGISTRY` as a build arg and pulls `go-dev` and
  `base` from it; `make podman-build` passes the injected value through.
- The kind node cannot reach Docker Hub. Preload the built image and
  `$DEV_REGISTRY/drycc/python-dev:latest` (the chart's init-container image);
  every imagePullPolicy is `IfNotPresent`. The sink and probe manifests are
  templated with the same derived image reference.
- The chart's init container always runs
  `netcat -v -u http://drycc-quickwit-indexer:7280` from
  `python-dev:latest`; the sink must be Ready and listening before the chart
  installs.
- The sink Service must be named `drycc-quickwit-indexer` and live in the
  chart release namespace, because the rendered `Base_URL` is a
  namespace-local service DNS name.
- The DaemonSet has no tolerations and mounts `hostPath: /var/log`; kind's
  single-node cluster schedules it on the control-plane node (same assumption
  as the Registry/Quickwit Deployments).
- `kubectl exec` sees the image ENV PATH, not the `install-stack` PATH; use
  absolute paths where needed and record the observed `python3` path.
- Host `kind`/`helm` are authoritative and recorded, never pinned (Registry
  convention). Helm v3 and v4 are accepted.
- The suite runs on the shared `type: e2e` Woodpecker agent (podman, kind,
  kubectl, helm, python3, curl) with registry access to pull `go-dev`,
  `base`, `python-dev`, and the `common` chart.
- English only in tracked files.

## 7. Approaches considered

| Approach | What it covers | Trade-offs | Decision |
|---|---|---|---|
| **A. Bash harness + recording in-cluster ingest sink** | Real image, chart, DaemonSet, plugin load, tail/filter/plugin pipeline, index templating, timestamp | Sink does not prove Quickwit indexing (Quickwit's suite owns that) | **Chosen** |
| B. Bash harness + real Quickwit stack | Adds real indexing and search | Requires Quickwit + RustFS + PostgreSQL fixtures and five Quickwit workloads; slow, flaky, duplicates another suite | Rejected |
| C. Python harness + recording sink | Same coverage as A | More code; fluentbit's image+chart shape matches the Registry/Quickwit bash convention | Rejected |

The bash harness follows the Registry suite convention-for-convention: `_tests/`
layout, kind/podman preflight, image preload, `ensure_base_install` for
self-contained scenarios, `E2E_REUSE`/`E2E_KEEP`/`E2E_ONLY` controls,
diagnostics on failure, and owned-resource cleanup. A small
`_tests/test_e2e_lib.sh` (fake binaries) locks in preflight, naming, cleanup,
and scenario registration, following the Registry/Database precedent.

## 8. Design

### 8.1 Topology

- One kind cluster per run, `drycc-fluentbit-e2e-<pid>-<epoch>`;
  `E2E_REUSE=1` keeps the fixed development cluster `drycc-fluentbit-e2e-dev`.
- Fixed release namespace `drycc-fluentbit` holds the chart and the sink.
- **Ingest sink fixture** (same namespace): ConfigMap with a Python stdlib
  `ThreadingHTTPServer`, Deployment `drycc-quickwit-indexer` running the
  preloaded `python-dev:latest` with `IfNotPresent`, ClusterIP Service
  `drycc-quickwit-indexer:7280`, and an `emptyDir` at `/data`. The server:
  - Reads numeric `FAIL_FIRST` (default `0`) and answers that many initial
    POSTs with HTTP `500`. Optional exact `FAIL_FIRST_PATH` scopes the failure
    count to one path; an empty path retains global fail-first behavior.
    `install_sink [fail-first-count] [exact-path]` renders both settings and
    waits for the rollout.
  - Each scoped attempt appends `{"path": ..., "status": ..., "body": ...}` to
    `/data/attempts.jsonl`; the synthetic body is capped at 64 KiB. Unrelated
    paths neither consume failures nor appear in this attempt log.
  - Each successful `POST /api/v1/<index>/ingest` → append
    `{"path": ..., "body": ...}` as one JSON line to `/data/requests.jsonl`
    and answer `200` with `{}`. Only successful responses are recorded.
  - `GET /__healthz` → `200` for the readiness probe.
  - Tolerates the chart init container's bare TCP connect (no HTTP request).
- **Log producers** (separate namespaces, applied per scenario): a Deployment
  `fluentbit-e2e-log` running the preloaded `python-dev:latest` and printing a
  fixed JSON line (`{"msg":"fluentbit-e2e-probe","seq":<n>}`) once per second.
  Uniqueness comes from the pod name, not a run marker, so no manifest
  templating is needed. Core uses `e2e-logs`; routing adds `e2e-logs-two`;
  prefix uses `e2e-logs-prefix`; retry uses `e2e-logs-retry`.

### 8.2 Harness layout

```text
_tests/
  fluentbit-e2e.sh    # orchestrator: preflight, kind, build, fixtures, scenarios, cleanup
  e2e_lib.sh          # helpers: waits, image preloads, sink assertions, diagnostics
  sink.yaml           # sink ConfigMap + Deployment + Service (namespace via kubectl -n)
  log-producer.yaml   # probe Deployment (namespace via kubectl -n)
  values.yaml         # chart value overrides for E2E (flush only)
  test_chart.sh       # helm-rendered chart regression (no cluster)
  test_e2e_lib.sh     # fake-binary unit tests for the harness
  README.md           # prerequisites, profiles, env, failure artifacts
```

### 8.3 Scenario matrix

**Core profile (PR gate)** — `install → ship → routing`

1. `install`
   - `setup_kind`; `build_and_load` the fluentbit image and
     `python-dev:latest`; `assert_preloaded_images`.
   - Ensure namespace `drycc-fluentbit`; apply `sink.yaml`; wait for the sink
     Deployment Ready and `/__healthz` from inside the cluster.
   - `helm dependency build charts/fluentbit`, then
     `helm upgrade --install fluentbit charts/fluentbit
     -n drycc-fluentbit --create-namespace -f _tests/values.yaml
     --set imageTag=$VERSION --set imagePullPolicy=IfNotPresent`.
   - Wait for `daemonset/drycc-fluentbit` rollout and Ready pods.
   - Assert inside the fluent-bit pod:
     - `/opt/drycc/fluent-bit/lib/out_quickwit.so` exists and is non-empty;
     - `fluent-bit --version` runs;
     - the rendered config contains
       `Index_Name logs-{{ .kubernetes.namespace_name | default "drycc-fluentbit" }}`
       and `Base_URL http://drycc-quickwit-indexer:7280` (chart contract);
     - the `NAMESPACE` env from the chart helper is present;
     - the fluent-bit process is running.
2. `ship`
   - `ensure_base_install`; apply `log-producer.yaml` to `e2e-logs`; wait for
     the probe pod Ready; read its pod name.
   - Bounded wait until the sink holds a record for
     `/api/v1/logs-e2e-logs/ingest` whose body mentions that pod name.
   - Parse the NDJSON body and assert:
     - `kubernetes.namespace_name == "e2e-logs"`;
     - `kubernetes.pod_name == <probe pod name>`;
     - `timestamp` exists and parses as RFC3339 (the plugin added it with
       `Json_Date_Format rfc3399`);
     - the probe text is present (exact field pinned live; CRI yields
       `message`, Docker yields `log`).
   - Assert no record for this probe went to the fallback index
     `/api/v1/logs-drycc-fluentbit/ingest`, proving the per-record template.
3. `routing`
   - `ensure_base_install`; apply one probe Deployment to `e2e-logs` and one
     to `e2e-logs-two`; wait for both pods.
   - Bounded wait for `/api/v1/logs-e2e-logs/ingest` and
     `/api/v1/logs-e2e-logs-two/ingest`.
   - Assert each index contains its own pod name and not the other's, proving
     the template is evaluated per record rather than baked by Helm.

**Extended profile (main/tag/cron)** — appends `prefix → restart → retry`

4. `prefix` (self-contained via `ensure_base_install`)
   - `helm upgrade` with `--set quickwit.logIndexPrefix=app-` and wait for the
     release; because the ConfigMap is mounted and carries no checksum
     annotation, `kubectl rollout restart daemonset/drycc-fluentbit` and wait.
   - Apply a probe to `e2e-logs-prefix`; assert
     `/api/v1/app-e2e-logs-prefix/ingest` receives it.
   - Revert with `-f _tests/values.yaml`, restart, and assert a new probe is
     routed to `/api/v1/logs-<ns>/ingest` again.
5. `restart` (self-contained via `ensure_base_install`)
   - Capture the highest `seq` received for a running probe in `e2e-logs`.
   - Record the fluent-bit pod UID, `kubectl delete pod -l app=drycc-fluentbit`,
     wait for the replacement and a new UID.
   - Assert the sink later receives a record with a higher `seq` for the same
     probe, proving the hostPath tail DB and shipping resume after replacement.
6. `retry` (self-contained via `ensure_base_install`)
   - Define `logs-e2e-logs-retry`, reinstall the sink with `install_sink 2
     /api/v1/logs-e2e-logs-retry/ingest`, wait for its rollout, and apply one
     producer in `e2e-logs-retry`. Unrelated indexes cannot consume the two
     scoped failures.
   - Bounded-wait with `sink_probe_seq_recovered` until ordered scoped attempts
     prove that the exact producer pod, index, and integer sequence `1`
     received HTTP `500` and then a later HTTP `200`. The helper rejects
     `200`→`500`, wrong-pod/index evidence, a missing failure, and a missing
     recovery. Producer sequences start at `0`; sequence `1` is an early
     numbered probe, not the first producer record.
   - Retain `sink_has_probe_seq` for the exact sequence in the successful
     request log. Assert the normal namespace/pod/probe/timestamp ship contract
     and read `.status.containerStatuses[?(@.name=="drycc-fluentbit")].restartCount`
     from the collector pod; it must be zero. Delete the producer after the
     assertions pass.

### 8.4 Assertion rules

- Pass/fail comes from the sink's recorded requests, Kubernetes status
  conditions, and pod file/content checks; never from `kubectl logs` text.
- Bounded condition waits (`wait_for`); the probe Deployment exists to make
  new container log files appear, so a fresh pod is always tailed from its
  start even with `Read_from_Head false`.
- Request bodies are parsed as NDJSON with host `python3` stdlib; paths and pod
  names use exact membership, never substring matching on the whole file.
- The sink records only successful raw requests in `/data/requests.jsonl`;
  assertions filter by path and exact pod name. Retry recovery instead reads
  the scoped `/data/attempts.jsonl` in order and requires an exact integer
  sequence to observe `500` before `200`. A reused cluster's accumulated
  history is harmless because a new sink rollout starts with an empty `emptyDir`.

### 8.5 Diagnostics and cleanup

- On failure: dump nodes, resources in `drycc-fluentbit` and the producer
  namespaces, events, current and previous fluent-bit container logs (last 100
  lines each), the sink logs, and a bounded tail of `/data/requests.jsonl`.
  Previous-container log collection is best-effort when no prior instance
  exists.
- `E2E_KEEP=1` preserves the cluster; `E2E_REUSE=1` reuses the fixed dev
  cluster.
- Cleanup stops nothing external (no port-forwards), deletes only this run's
  cluster, and removes only a kubeconfig under `$E2E_TMP`; an inherited
  `KUBECONFIG` is preserved.

### 8.6 Chart regression and harness unit tests

- `_tests/test_chart.sh` renders the chart with `helm template` (after
  `helm dependency build`) and asserts with `python3`: DaemonSet image/
  pullPolicy wiring, ServiceAccount, init container image and netcat args,
  ConfigMap `Base_URL` and the Go-template `Index_Name`, plugin path, and the
  absence of RBAC. Runs with only `helm` + `python3`, no cluster.
- `_tests/test_e2e_lib.sh` uses fake `kind`/`kubectl`/`helm`/`podman`
  executables to test: missing-tool failure, cluster naming (reuse vs unique),
  helm v3/v4 accepted and v2 rejected, cleanup ownership (never
  `kind delete clusters`; preserve an inherited `KUBECONFIG`), `--list` for
  both profiles, unknown `--only` exits 2, globally and path-scoped fail-first
  responses, unrelated-path isolation, bounded attempt and successful-only
  recording, exact pod/index/sequence and attempt-order matching, retry wiring,
  previous-container diagnostics, and static checks on `sink.yaml` /
  `log-producer.yaml` / `values.yaml`.

### 8.7 CI and local entry points

- `.woodpecker/e2e-linux.yml` (`labels: type: e2e`):
  - `e2e-smoke`: `make test-chart` + `PROFILE=core _tests/fluentbit-e2e.sh`
    on `pull_request`/`push`/`tag`/`cron`;
  - `e2e-extended`: `PROFILE=extended _tests/fluentbit-e2e.sh` on
    `push`/`tag`/`cron`;
  - `depends_on: [{name: test-linux, optional: true}]`. `test-linux.yml` runs
    on `push`/`tag`/`cron` only, and Woodpecker excludes any workflow whose
    **required** dependency was filtered out by its `when` conditions; a
    required `depends_on: test-linux` would therefore silently drop the core
    E2E from every pull request. `optional: true` keeps the ordering when the
    style gate is present and lets the core E2E run without it on PRs. If the
    deployed Woodpecker server predates optional workflow dependencies, add
    `pull_request` to `test-linux.yml`'s events instead.
  - both steps pass `CODENAME` and `DEV_REGISTRY` from Woodpecker secrets
    (`from_secret: codename` / `dev_registry`); the harness fails early when
    either is missing.
- `.woodpecker/build-linux.yml`: `depends_on` gains `e2e-linux`.
- `.woodpecker/chart.yaml`: `depends_on: [manifest, e2e-linux]`.
- `Makefile`: `test-chart`, `test-e2e`, `test-e2e-extended`,
  `test-e2e-unit`; `SHELL_SCRIPTS := $(wildcard _tests/*.sh)` and `shellcheck`
  in `style-check` (go-dev ships shellcheck, Registry/Quickwit precedent).
- `.gitignore`: ignore generated `charts/*/charts/` and `charts/*/Chart.lock`
  from `helm dependency build`.
- Local development: `E2E_REUSE=1` and optionally `E2E_KEEP=1`.

## 9. Decisions made in this design

These are my calls, open to correction:

- **Recording sink instead of a real Quickwit stack** — component boundary
  correctness; Quickwit's own suite proves indexing/search.
- **Reuse `python-dev:latest` for the sink and probes** — it is already
  required by the chart init container, so the suite preloads exactly one
  extra image and no new pin/digest.
- **Fixed release namespace `drycc-fluentbit`** — the sink Service is
  namespace-local by chart design; producers live in other namespaces so the
  namespace-derived index is observable.
- **Per-pod uniqueness, not per-run manifests** — pod names are unique and
  already appear in `kubernetes.pod_name`; this avoids templating the producer
  manifest and keeps assertions exact.
- **`Read_from_Head false` (chart default) with new probes** — a new probe pod
  creates a new log file that is tailed from its start; no tail DB reset is
  needed, including on `E2E_REUSE`.
- **Core = install/ship/routing; extended = prefix/restart/retry** — keeps the
  PR path focused and puts config-change and recovery behavior on main/tag/cron.
- **Publication gated on E2E**, matching Registry/Quickwit.
- **The E2E workflow's dependency on `test-linux` is optional** — Woodpecker
  drops a workflow when a required dependency was filtered out, and
  `test-linux` does not run on pull requests; `optional: true` lets the core
  E2E stay a PR gate.

## 10. Left to the builder

- Verify live which record field carries the probe text under kind's CRI
  (`message` vs `log`) and whether `Keep_Log Off` removes it; pin the assertion
  to the observed field, or produce a JSON payload that survives `Merge_Log`.
- Verify the sink runs via the `python-dev` `init-stack` entrypoint with
  `args: [python3, /srv/sink.py]`, and that the emptyDir is writable.
- Verify the DaemonSet schedules on the kind control-plane node (no taint) and
  that `hostPath /var/log` exposes `/var/log/containers/*.log`.
- Verify the built plugin loads under fluent-bit 5.1.5 (`fluent-bit --version`,
  plugin registration) and record any ABI/version finding.
- Confirm the rendered `Index_Name` survives `tpl` exactly as observed during
  design (`logs-{{ .kubernetes.namespace_name | default "drycc-fluentbit" }}`)
  and that a record's namespace yields `logs-<namespace>`.
- Decide runner timeouts and whether extended runs need a larger timeout.
- Confirm the `helm dependency build` artifacts and update `.gitignore`.
- Confirm the deployed Woodpecker server supports optional workflow
  dependencies (`optional: true`, upstream since 2026-05); otherwise add
  `pull_request` to `test-linux.yml`'s events.

## 11. Risks

- **Plugin/image compatibility** (c-shared build against fluent-bit 5.1.5) is
  the main unknown; the suite will expose it, and a failure may require a
  separate image fix.
- **Kind scheduling/hostPath assumptions**: if the control-plane is tainted or
  `/var/log/containers` is not visible, the DaemonSet or the tail input fails;
  the install scenario fails loudly with diagnostics.
- **Marker field drift under CRI** could make the probe-text assertion
  brittle; the design pins the path/metadata/timestamp assertions that do not
  depend on it, and leaves the text field to a live check.
- **`:latest` drift** for `python-dev`: the harness preloads exactly what the
  host pulled and records the digest; `IfNotPresent` keeps the node from
  re-pulling.
- **Image build time** adds minutes per run; preloading and the core/extended
  split mitigate it.
- **Shared e2e agent capacity**: one cluster with a DaemonSet plus small
  fixtures is light compared with the Quickwit suite.

## 12. Rollout

Delivered in this order, each verified before the next:

1. Harness skeleton, preflight, kind lifecycle, fake-binary unit tests.
2. Sink fixture, chart install, `install` scenario, `test-chart`.
3. `ship`, then `routing`, completing the core profile.
4. Extended `prefix`, then `restart`.
5. Makefile, README, CI pipeline, publication gating, and a recorded live
   evidence run.

## 13. Evidence

Verified on 2026-12-07 with rootless podman 5.8.1 (cgroup v2), kind v0.33.0
(`kindest/node:v1.37.0`), kubectl v1.36.1, helm v4.2.0, and the built image
`$DEV_REGISTRY/drycc/fluentbit:e2e-*` (`registry.drycc.dev` for the recorded
runs; both runs injected `DEV_REGISTRY=registry.drycc.dev` and
`CODENAME=trixie` explicitly).

- Core profile on a fresh cluster
  (`drycc-fluentbit-e2e-107039-1796632170`): `install`, `ship`, `routing`
  PASS.
- Extended profile on a fresh cluster
  (`drycc-fluentbit-e2e-159621-1796632389`): `install`, `ship`, `routing`,
  `prefix`, `restart` PASS.
- After making `DEV_REGISTRY`/`CODENAME` required and threading them through
  the Dockerfile, chart `imageRegistry`, and sink/probe manifests, a fresh
  core run with `DEV_REGISTRY=registry.drycc.dev CODENAME=trixie` passed
  `install`/`ship`/`routing` (image `e2e-da5e4f9-*`), and `prefix` passed on
  the reused cluster.

Live findings pinned in the harness:

- Under kind's CRI, `Merge_Log` merges the probe's JSON into the record, so
  the probe text arrives as a top-level `msg` and the metadata as
  `kubernetes.namespace_name`/`kubernetes.pod_name`.
- The producer's first log line can be empty (`"log":""`); the probe-text
  assertion therefore requires at least one matching record to carry it, not
  every record in a flush.
- The plugin adds `timestamp` in RFC3339 UTC (`...Z`) via
  `Json_Date_Format rfc3399`.
- Index routing is per record: `e2e-logs` produced
  `/api/v1/logs-e2e-logs/ingest` and `e2e-logs-two` produced
  `/api/v1/logs-e2e-logs-two/ingest` with no cross-contamination.

Environment note: the first fresh runs were blocked by the runner's per-user
keyring quota (200 keys); after raising `kernel.keys.maxkeys`/`maxbytes` to
1000/200000, both profiles completed. This is a runner resource limit, not a
suite dependency; the harness documents it in `_tests/README.md`.

Unit and rendered-chart tests (`make test-e2e-unit`, `make test-chart`) pass
and create no cluster; they are implementation evidence, not a substitute for
the two recorded E2E runs above.