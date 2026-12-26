# Fluentbit tests

## E2E harness (kind)

`fluentbit-e2e.sh` is the component E2E orchestrator; `e2e_lib.sh` holds the
shared helpers (preflight, kind lifecycle, image preload, sink assertions,
diagnostics, cleanup), following the Registry/Quickwit harness convention.

The suite builds the real image from the current commit, installs the real Helm
chart into a disposable kind cluster, runs a recording Quickwit ingest sink,
and proves the log-shipping contract end to end. Every pass/fail assertion
comes from the sink's recorded HTTP requests, Kubernetes status, or files
inside a pod — never from fluent-bit's own log text.

### Topology

- One kind cluster per run, `drycc-fluentbit-e2e-<pid>-<epoch>`;
  `E2E_REUSE=1` keeps the fixed development cluster `drycc-fluentbit-e2e-dev`.
- Fixed release namespace `drycc-fluentbit` holds the chart and the sink.
- **Ingest sink** (`_tests/sink.yaml`): a `python-dev:latest` HTTP server named
  `drycc-quickwit-indexer` on port `7280`. Its numeric `FAIL_FIRST` setting
  (default `0`) rejects that many initial POSTs with HTTP `500`. An optional
  exact `FAIL_FIRST_PATH` scopes both the rejection count and attempt evidence
  to that path; without it, fail-first behavior remains global. `install_sink
  [fail-first-count] [exact-path]` renders both settings and waits for the
  rollout. Scoped attempts append `path`, `status`, and the synthetic request
  body (capped at 64 KiB) to `/data/attempts.jsonl`. Successful requests answer
  `200` with `{}`, and only successful request bodies are recorded in
  `/data/requests.jsonl`. The sink serves `/__healthz` for its readiness probe.
  The chart's `Base_URL` is namespace-local, so the fixture must live in the
  release namespace.
- **Log probes** (`_tests/log-producer.yaml`): a Deployment in a separate
  namespace that writes
  `{"msg":"fluentbit-e2e-probe","seq":<n>}` once per second. Fluent-bit tails
  the node's `/var/log/containers/*.log`; the probe pod name (unique per run)
  is the correlation key.

### Scenarios

Core profile (`PROFILE=core`, PR gate) — `install → ship → routing`:

- `install`: build and preload the fluentbit image and `python-dev:latest`,
  apply the sink, install the chart with `imagePullPolicy=IfNotPresent`, wait
  for the DaemonSet, then assert the plugin `.so` exists, `fluent-bit
  --version` runs, the rendered `Base_URL`/`Index_Name`/plugin `Path` match
  the chart contract, `NAMESPACE` is set, and the fluent-bit process runs.
- `ship`: create a probe in `e2e-logs`, wait for a recorded
  `/api/v1/logs-e2e-logs/ingest` whose body carries the probe pod, then parse
  the NDJSON and assert `kubernetes.namespace_name`, `kubernetes.pod_name`, the
  probe text, and an RFC3339 `timestamp` added by the plugin. Also assert the
  probe did **not** go to the fallback `logs-drycc-fluentbit` index.
- `routing`: create probes in `e2e-logs` and `e2e-logs-two`; assert
  `logs-e2e-logs` and `logs-e2e-logs-two` each receive their own pod and no
  record from the other namespace. This proves the `Index_Name` Go template is
  evaluated per record, not baked by Helm.

Extended profile (`PROFILE=extended`, main/tag/cron) — appends
`prefix → restart → retry`:

- `prefix`: upgrade the chart with `quickwit.logIndexPrefix=app-`, restart the
  DaemonSet (the mounted ConfigMap has no checksum annotation, so Helm alone
  does not roll the pods), and assert `app-e2e-logs-prefix`. Revert to
  `_tests/values.yaml`, restart, and assert `logs-<ns>` again.
- `restart`: capture the highest probe `seq` and the fluent-bit pod UID,
  delete the pod, wait for a new UID, then wait for a higher `seq` for the same
  probe. This proves the hostPath tail DB and shipping resume after pod
  replacement.
- `retry`: define `logs-e2e-logs-retry`, then reinstall the sink with
  `install_sink 2 /api/v1/logs-e2e-logs-retry/ingest` so unrelated indexes
  cannot consume the failures. After creating one probe, a bounded wait uses
  `sink_probe_seq_recovered` to require ordered attempt evidence for exact
  sequence `1`, pod, and index: HTTP `500` followed by a later HTTP `200`.
  The helper rejects `200`→`500`, wrong-pod/index matches, and missing failure
  or recovery. The scenario also retains the successful `sink_has_probe_seq`
  assertion, normal ship contract, and zero collector restart count. Producer
  sequences start at `0`; requiring sequence `1`, rather than only a later
  sequence, proves that early probe traffic survives transient ingest failures.

### Build, preload, and chart install

`build_and_load` requires `DEV_REGISTRY` and `CODENAME` (injected by
Woodpecker; the harness has no defaults) and runs `make podman-build` with
`DRYCC_REGISTRY=$DEV_REGISTRY VERSION=e2e-<short-sha>-<epoch>
CODENAME=$CODENAME`. It preloads the built image and
`$DEV_REGISTRY/drycc/python-dev:latest` into the run's kind cluster via
`kind load image-archive`, then asserts both with `crictl inspecti` inside the
control-plane container.

`install_chart` runs `helm dependency build charts/fluentbit` and:

```bash
helm upgrade --install fluentbit charts/fluentbit \
  -n drycc-fluentbit --create-namespace \
  -f _tests/values.yaml \
  --set imageTag=$VERSION \
  --set imageRegistry=$DEV_REGISTRY \
  --set imagePullPolicy=IfNotPresent
```

`_tests/values.yaml` only shortens `flush` to 1s; every other chart value
stays at its shipped default.

### Prerequisites

- `podman`, `kind`, `kubectl`, `helm`, `python3`, `curl`, and `make` on
  `PATH`. The host kind/helm are authoritative and recorded, not pinned
  (Registry convention); Helm v3 and v4 are accepted.
- Rootless podman requires cgroup v2 with user delegation. The preflight fails
  loudly on rootless cgroup v1.
- The host needs registry access to `$DEV_REGISTRY` for the image build
  (`go-dev`, `base`, `python-dev`) and `helm dependency build` (`common`
  chart). The kind node does not: every fixture image is preloaded.
- Nested containers must be able to create their session keyrings. A host at
  the per-user keyring quota fails `kind create cluster` with
  `crun: join keyctl ... Disk quota exceeded`; free stale kind clusters or
  raise `kernel.keys.maxkeys`/`maxbytes` on the runner.

### Running

```bash
make test-chart            # helm-rendered chart regression, no cluster
make test-e2e-unit         # fake-binary harness tests, no cluster
make test-e2e              # PROFILE=core
make test-e2e-extended     # PROFILE=extended
_tests/fluentbit-e2e.sh --list
_tests/fluentbit-e2e.sh --only install
_tests/fluentbit-e2e.sh --only ship      # ensure_base_install makes it self-contained
_tests/fluentbit-e2e.sh --only routing
PROFILE=extended _tests/fluentbit-e2e.sh --only prefix
PROFILE=extended _tests/fluentbit-e2e.sh --only restart
PROFILE=extended _tests/fluentbit-e2e.sh --only retry
```

Environment:

- `PROFILE=core|extended` — scenario profile (default `core`).
- `E2E_REUSE=1` — reuse the fixed `drycc-fluentbit-e2e-dev` cluster; its
  kubeconfig lives under `~/.cache/drycc-fluentbit-e2e/`.
- `E2E_KEEP=1` — keep the cluster and artifacts after the run.
- `E2E_ONLY=<scenario>` — run one scenario (hyphenated name).
- `VERSION` — image tag built and installed (default
  `e2e-<short-sha>-<epoch>`).
- `DEV_REGISTRY` — registry injected by Woodpecker (required; no default).
- `CODENAME` — base image codename injected by Woodpecker (required; no
  default).
- `PYTHON_DEV_IMAGE` — init-container/sink/probe image (default
  `$DEV_REGISTRY/drycc/python-dev:latest`).

### Diagnostics and cleanup

On failure the harness dumps nodes, resources in `drycc-fluentbit` and the
probe namespaces, events, current and previous fluent-bit container logs (last
100 lines), sink logs, and a bounded tail of `/data/requests.jsonl` under
`$E2E_TMP/diagnostics`. Previous-container logs are best-effort because a pod
without a prior container instance has none.

`cleanup` deletes only the cluster this run created (never
`kind delete clusters`) and removes only a kubeconfig under `$E2E_TMP`; an
inherited `KUBECONFIG` is preserved. `E2E_KEEP=1`/`E2E_REUSE=1` skip cleanup.

### CI

`.woodpecker/e2e-linux.yml` runs on the shared `type: e2e` agent:

- `e2e-smoke`: `make test-chart` + core profile on
  `pull_request`/`push`/`tag`/`cron`;
- `e2e-extended`: extended profile on `push`/`tag`/`cron`.

The workflow's dependency on `test-linux` is `optional: true`: `test-linux`
runs on push/tag/cron only, and Woodpecker excludes dependents of a filtered
workflow, so a required dependency would silently drop the core E2E from every
pull request. Publication (`build-linux`, `chart`) depends on `e2e-linux`.

### Verification

Verified on 2026-12-07 with rootless podman 5.8.1 (cgroup v2), kind v0.33.0
(`kindest/node:v1.37.0`), kubectl v1.36.1, helm v4.2.0, and the built image
`$DEV_REGISTRY/drycc/fluentbit:e2e-c45aa46-*` (`registry.drycc.dev` for the
recorded runs).

- Core (fresh cluster `drycc-fluentbit-e2e-107039-1796632170`):
  `install`, `ship`, `routing` PASS.
- Extended (fresh cluster `drycc-fluentbit-e2e-159621-1796632389`):
  `install`, `ship`, `routing`, `prefix`, `restart` PASS.

Live CRI findings: `Merge_Log` merges the probe's JSON, so the probe text
arrives as a top-level `msg`; the first log line can be empty; the plugin's
`timestamp` is RFC3339 UTC (`...Z`). The first runs hit the runner's
per-user keyring quota (200 keys); after raising `kernel.keys.maxkeys`/
`maxbytes` to 1000/200000 both profiles completed.

Unit and rendered-chart tests create no cluster and are implementation
evidence only; real E2E evidence requires a recorded `make test-e2e` /
`make test-e2e-extended` run or the Woodpecker `e2e-linux` workflow.