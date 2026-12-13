#!/usr/bin/env bash
# Shared helpers for the fluentbit component E2E harness (kind).
#
# Sourced by _tests/fluentbit-e2e.sh and the fake-binary unit tests. This file
# defines constants and lifecycle helpers only; scenario bodies live in the
# orchestrator.

E2E_LIB_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
E2E_REPO_ROOT=$(cd "$E2E_LIB_DIR/.." && pwd)

FLUENTBIT_NAMESPACE=${FLUENTBIT_NAMESPACE:-drycc-fluentbit}
# DEV_REGISTRY and CODENAME are injected by Woodpecker. They are deliberately
# not defaulted here: every image reference, build arg, and chart value must
# use the values the pipeline supplied.
DEV_REGISTRY=${DEV_REGISTRY:-}
CODENAME=${CODENAME:-}
PYTHON_DEV_IMAGE=${PYTHON_DEV_IMAGE:-}
FLUENTBIT_IMAGE_PREFIX=${FLUENTBIT_IMAGE_PREFIX:-}
DRYCC_REGISTRY=${DRYCC_REGISTRY:-}
PROFILE=${PROFILE:-core}
E2E_REUSE=${E2E_REUSE:-0}
E2E_KEEP=${E2E_KEEP:-0}
E2E_ONLY=${E2E_ONLY:-}
E2E_TMP_OWNED=${E2E_TMP_OWNED:-0}
if [ -z "${E2E_TMP:-}" ]; then
  E2E_TMP=$(mktemp -d -t drycc-fluentbit-e2e.XXXXXX)
  E2E_TMP_OWNED=1
fi
E2E_TMP=${E2E_TMP%/}
mkdir -p "$E2E_TMP"

log() {
  printf '==> %s\n' "$*"
}

warn() {
  printf 'WARN: %s\n' "$*" >&2
}

# fail prints the message, dumps bounded diagnostics unless disabled, and
# exits nonzero. Diagnostics are best effort and never mask the failure.
fail() {
  printf 'FAIL: %s\n' "$*" >&2
  if [ "${E2E_NO_DIAGNOSTICS:-0}" != "1" ] && declare -F dump_diagnostics > /dev/null; then
    dump_diagnostics || true
  fi
  exit 1
}

require_cmd() {
  local -a missing=()
  local name
  for name in "$@"; do
    if ! command -v "$name" > /dev/null 2>&1; then
      missing+=("$name")
    fi
  done
  if [ "${#missing[@]}" -gt 0 ]; then
    fail "missing required command(s): ${missing[*]}"
  fi
}

# require_e2e_env: DEV_REGISTRY and CODENAME come from Woodpecker secrets and
# have no harness defaults. Derive every image reference from them so the
# build, chart, and fixtures all use the injected registry.
require_e2e_env() {
  : "${DEV_REGISTRY:?DEV_REGISTRY must be set by Woodpecker; no default is allowed}"
  : "${CODENAME:?CODENAME must be set by Woodpecker; no default is allowed}"
  PYTHON_DEV_IMAGE=${PYTHON_DEV_IMAGE:-${DEV_REGISTRY}/drycc/python-dev:latest}
  FLUENTBIT_IMAGE_PREFIX=${FLUENTBIT_IMAGE_PREFIX:-${DEV_REGISTRY}/drycc/fluentbit}
  DRYCC_REGISTRY=${DRYCC_REGISTRY:-$DEV_REGISTRY}
  export DEV_REGISTRY CODENAME PYTHON_DEV_IMAGE FLUENTBIT_IMAGE_PREFIX DRYCC_REGISTRY
}

# wait_for <timeout-seconds> <command...>: poll until the command succeeds or
# the bounded timeout expires. No fixed sleep is used for propagation.
wait_for() {
  local timeout=$1
  shift
  local deadline=$((SECONDS + timeout))
  while :; do
    if "$@" > /dev/null 2>&1; then
      return 0
    fi
    if [ "$SECONDS" -ge "$deadline" ]; then
      return 1
    fi
    sleep 2
  done
}

e2e_cluster_name() {
  if [ "${E2E_REUSE:-0}" = "1" ]; then
    printf 'drycc-fluentbit-e2e-dev'
  else
    printf 'drycc-fluentbit-e2e-%s-%s' "$$" "$(date +%s)"
  fi
}

# Rootless podman needs a unified cgroup hierarchy for kind nodes; fail loudly
# here instead of deep inside `kind create cluster`.
check_podman_prerequisites() {
  local rootless cgroup_version
  rootless=$(podman info --format '{{.Host.Security.Rootless}}' 2> /dev/null) \
    || fail "podman info failed; check that podman is usable for this user"
  cgroup_version=$(podman info --format '{{.Host.CgroupsVersion}}' 2> /dev/null) \
    || cgroup_version=
  if [ -z "$cgroup_version" ]; then
    # Older podman releases spell the template field without the "s".
    cgroup_version=$(podman info --format '{{.Host.CgroupVersion}}' 2> /dev/null) \
      || cgroup_version=
  fi
  [ -n "$cgroup_version" ] || fail "could not determine the podman cgroup version"
  log "podman: rootless=$rootless cgroup=$cgroup_version"
  if [ "$rootless" = "true" ] && [ "$cgroup_version" != "v2" ]; then
    fail "rootless podman requires cgroup v2 for kind (found $cgroup_version)"
  fi
}

setup_kind() {
  require_cmd podman kind kubectl helm curl python3
  # This harness always runs kind on podman, even on hosts with the docker
  # CLI; an inherited provider choice is never overridden.
  if [ -z "${KIND_EXPERIMENTAL_PROVIDER:-}" ]; then
    export KIND_EXPERIMENTAL_PROVIDER=podman
  fi
  local kind_actual helm_actual
  kind_actual=$(kind version 2> /dev/null | awk '{print $2}')
  helm_actual=$(helm version --short 2> /dev/null)
  log "preflight: kind=${kind_actual:-unknown} helm=${helm_actual:-unknown} podman=$(podman --version 2> /dev/null) kubectl=$(kubectl version --client 2> /dev/null | head -n 1)"
  case "$helm_actual" in
    v3.* | v4.*) ;;
    *) fail "helm v3 or v4 required, found ${helm_actual:-unknown}" ;;
  esac
  check_podman_prerequisites
  if [ "${E2E_REUSE:-0}" = "1" ] && kind get clusters 2> /dev/null | grep -qx "$CLUSTER"; then
    log "reuse kind cluster $CLUSTER"
    kubectl wait --for=condition=Ready nodes --all --timeout=180s
    return
  fi
  log "create kind cluster $CLUSTER"
  log "runner: cpus=$(nproc 2> /dev/null || echo unknown) mem_kb=$(awk '/MemTotal/ {print $2}' /proc/meminfo 2> /dev/null || echo unknown)"
  local config="$E2E_TMP/kind-$CLUSTER.yaml"
  cat > "$config" << EOF
kind: Cluster
apiVersion: kind.x-k8s.io/v1alpha4
nodes:
- role: control-plane
EOF
  kind create cluster --name "$CLUSTER" --config "$config" --kubeconfig "$KUBECONFIG" \
    || fail "kind cluster creation failed; check the runner CPU/memory/disk"
  kubectl wait --for=condition=Ready nodes --all --timeout=180s
}

# prepare_environment: cluster preflight only. Fixtures and the chart install
# live in the install scenario so single scenarios can run against a reused
# cluster.
prepare_environment() {
  setup_kind
  require_e2e_env
}

# --------------------------------------------------------- image preloading

# kind_load_image <image>: pull when needed (always for digest-pinned
# references), save a docker archive, and load it into this run's cluster.
kind_load_image() {
  local image=$1 archive
  if [[ "$image" == *@sha256:* ]]; then
    podman pull "$image" > /dev/null
  elif ! podman image exists "$image" > /dev/null 2>&1; then
    podman pull "$image" > /dev/null
  fi
  archive="$E2E_TMP/image-$(printf '%s' "$image" | tr '/:@' '___').tar"
  podman save --format docker-archive -o "$archive" "$image" > /dev/null
  kind load image-archive "$archive" --name "$CLUSTER" > /dev/null
  rm -f "$archive"
}

# assert_preloaded_images <reference...>: every reference must be visible to
# the node's container runtime, so no pod depends on registry egress.
assert_preloaded_images() {
  local image ref
  for image in "$@"; do
    ref=${image%%@*}
    # crictl inspecti resolves the exact repository:tag reference; crictl
    # images prints the repository and tag in separate columns, so a combined
    # "repo:tag" grep would never match.
    podman exec "${CLUSTER}-control-plane" crictl inspecti "$ref" \
      > /dev/null 2>&1 \
      || fail "image $ref was not preloaded into kind"
  done
}

# build_and_load: build the image from the current commit and preload it with
# the chart's init-container image.
build_and_load() {
  require_e2e_env
  require_cmd make git
  export VERSION=${VERSION:-e2e-$(git -C "$E2E_REPO_ROOT" rev-parse --short HEAD)-$(date +%s)}
  local image="${FLUENTBIT_IMAGE_PREFIX}:${VERSION}"
  log "build $image"
  make -C "$E2E_REPO_ROOT" podman-build \
    DRYCC_REGISTRY="$DRYCC_REGISTRY" \
    VERSION="$VERSION" \
    CODENAME="$CODENAME"
  kind_load_image "$image"
  kind_load_image "$PYTHON_DEV_IMAGE"
  assert_preloaded_images "$image" "$PYTHON_DEV_IMAGE"
  export FLUENTBIT_IMAGE=$image
}

# ---------------------------------------------------------- log probes/sink

apply_log_producer() {
  local namespace=$1
  require_e2e_env
  ensure_namespace "$namespace"
  sed "s|__PYTHON_DEV_IMAGE__|${PYTHON_DEV_IMAGE}|g" \
    "$E2E_LIB_DIR/log-producer.yaml" \
    | kubectl apply -n "$namespace" -f - > /dev/null
  kubectl -n "$namespace" rollout status deployment/fluentbit-e2e-log \
    --timeout=120s
  kubectl -n "$namespace" wait --for=condition=Ready pod \
    -l app=fluentbit-e2e-log --timeout=120s
}

producer_pod() {
  kubectl -n "$1" get pod -l app=fluentbit-e2e-log \
    -o jsonpath='{.items[0].metadata.name}'
}

delete_log_producer() {
  kubectl -n "$1" delete deployment fluentbit-e2e-log --ignore-not-found \
    > /dev/null 2>&1 || true
}

# sink_requests prints the sink's raw JSONL request log. A missing file (no
# request yet) is an empty result, never a failure.
sink_requests() {
  kubectl -n "$FLUENTBIT_NAMESPACE" exec deployment/drycc-quickwit-indexer \
    -- cat /data/requests.jsonl 2> /dev/null || true
}

# sink_attempts prints scoped HTTP attempt evidence. A missing file means no
# scoped request has arrived yet and is an empty result, never a failure.
sink_attempts() {
  kubectl -n "$FLUENTBIT_NAMESPACE" exec deployment/drycc-quickwit-indexer \
    -- cat /data/attempts.jsonl 2> /dev/null || true
}

# sink_has_record <index> <pod>: true when the sink recorded a POST for
# /api/v1/<index>/ingest whose NDJSON body contains a record whose
# kubernetes.pod_name is exactly <pod>. Matching the metadata, not an arbitrary
# substring, keeps fluent-bit's own log lines (which can mention a probe
# filename) from creating false positives.
sink_has_record() {
  local index=$1 pod=$2 requests
  requests=$(sink_requests) || return 1
  [ -n "$requests" ] || return 1
  printf '%s\n' "$requests" | python3 -c '
import json
import sys

index, pod = sys.argv[1], sys.argv[2]
want = "/api/v1/" + index + "/ingest"
found = False
# Consume all input before exiting: an early exit closes the pipe and makes
# the producing printf fail with SIGPIPE under set -o pipefail.
for line in sys.stdin:
    line = line.strip()
    if not line:
        continue
    try:
        record = json.loads(line)
    except ValueError:
        continue
    if record.get("path") != want:
        continue
    for entry in (record.get("body") or "").splitlines():
        entry = entry.strip()
        if not entry:
            continue
        try:
            payload = json.loads(entry)
        except ValueError:
            continue
        k8s = payload.get("kubernetes") or {}
        if k8s.get("pod_name") == pod:
            found = True
sys.exit(0 if found else 1)
' "$index" "$pod"
}

# sink_body_for <index> <pod> [needle]: print the matching ingest body
# (NDJSON). With a needle, only a request body that contains it is selected;
# this skips a probe's empty boot line and finds the real log payload.
sink_body_for() {
  local index=$1 pod=$2 needle=${3:-} requests
  requests=$(sink_requests) || return 1
  printf '%s\n' "$requests" | python3 -c '
import json
import sys

index, pod = sys.argv[1], sys.argv[2]
needle = sys.argv[3] if len(sys.argv) > 3 else ""
want = "/api/v1/" + index + "/ingest"
body = None
# Consume all input before exiting: see sink_has_record.
for line in sys.stdin:
    line = line.strip()
    if not line:
        continue
    try:
        record = json.loads(line)
    except ValueError:
        continue
    if record.get("path") != want:
        continue
    record_body = record.get("body") or ""
    if needle and needle not in record_body:
        continue
    for entry in record_body.splitlines():
        entry = entry.strip()
        if not entry:
            continue
        try:
            payload = json.loads(entry)
        except ValueError:
            continue
        k8s = payload.get("kubernetes") or {}
        if body is None and k8s.get("pod_name") == pod:
            body = record_body
if body is None:
    sys.exit(1)
sys.stdout.write(body)
' "$index" "$pod" "$needle"
}

# sink_probe_body_ready <index> <pod>: bounded-wait helper that writes the
# first ingest body carrying the probe text to $E2E_TMP/sink-body.
sink_probe_body_ready() {
  local body
  body=$(sink_body_for "$1" "$2" "fluentbit-e2e-probe") || return 1
  [ -n "$body" ] || return 1
  printf '%s' "$body" > "$E2E_TMP/sink-body"
}

# assert_ship_contract <index> <namespace> <pod>: parse the ingested NDJSON
# and require the source namespace, pod name, at least one probe record, and
# RFC3339 timestamps added by the plugin. The producer's first log line can be
# empty, so the probe text must appear in at least one matching record, not
# every record in the flush.
assert_ship_contract() {
  local index=$1 namespace=$2 pod=$3 body
  wait_for 60 sink_probe_body_ready "$index" "$pod" \
    || fail "no probe sink record for $index / $pod"
  body=$(cat "$E2E_TMP/sink-body")
  [ -n "$body" ] || fail "empty sink body for $index / $pod"
  printf '%s' "$body" | python3 -c '
import datetime
import json
import sys

namespace, pod = sys.argv[1], sys.argv[2]
raw = sys.stdin.read()
matched = 0
probe_seen = False
for line in raw.splitlines():
    line = line.strip()
    if not line:
        continue
    try:
        record = json.loads(line)
    except ValueError as error:
        sys.exit(f"ingest body is not NDJSON: {error}")
    k8s = record.get("kubernetes") or {}
    if k8s.get("pod_name") != pod:
        continue
    matched += 1
    if "fluentbit-e2e-probe" in line:
        probe_seen = True
    actual_namespace = k8s.get("namespace_name")
    if actual_namespace != namespace:
        sys.exit("record namespace_name %r != %r" % (actual_namespace, namespace))
    timestamp = record.get("timestamp")
    if not isinstance(timestamp, str):
        sys.exit(f"record has no string timestamp: {timestamp!r}")
    try:
        datetime.datetime.fromisoformat(timestamp.replace("Z", "+00:00"))
    except ValueError as error:
        sys.exit(f"timestamp is not RFC3339: {timestamp!r}: {error}")
if matched == 0:
    sys.exit("ingest body had no record for the probe pod")
if not probe_seen:
    sys.exit("no matching record contains the probe text")
' "$namespace" "$pod" \
    || fail "ship contract failed for $index / $pod"
}

# max_probe_seq <index> <pod>: highest probe seq the sink recorded for a
# matching ingest request. The producer writes {"msg":...,"seq":N}; under CRI
# the value arrives escaped inside the record (seq\":N) or merged (seq":N), so
# match both shapes.
max_probe_seq() {
  local index=$1 pod=$2 requests
  requests=$(sink_requests) || return 1
  [ -n "$requests" ] || return 1
  printf '%s\n' "$requests" | python3 -c '
import json
import re
import sys

index, pod = sys.argv[1], sys.argv[2]
want = "/api/v1/" + index + "/ingest"
values = []
# Scan every matching request body: a pod has one body per flush, so the
# highest seq after a pod replacement is only visible across all of them.
for line in sys.stdin:
    line = line.strip()
    if not line:
        continue
    try:
        record = json.loads(line)
    except ValueError:
        continue
    if record.get("path") != want:
        continue
    for entry in (record.get("body") or "").splitlines():
        entry = entry.strip()
        if not entry:
            continue
        try:
            payload = json.loads(entry)
        except ValueError:
            continue
        k8s = payload.get("kubernetes") or {}
        if k8s.get("pod_name") != pod:
            continue
        seq = payload.get("seq")
        if isinstance(seq, int):
            values.append(seq)
        else:
            values += [int(value) for value in re.findall(r"seq\\?\"?:?\s*(\d+)", entry)]
if not values:
    sys.exit("no probe seq found in the ingest bodies")
print(max(values))
' "$index" "$pod"
}

# sink_has_probe_seq <index> <pod> <seq>: true only when a successful ingest
# body contains the exact pod and integer sequence. Both merged JSON and the
# escaped sequence shape produced by CRI are accepted, as in max_probe_seq.
sink_has_probe_seq() {
  local index=$1 pod=$2 wanted_seq=$3 requests
  [[ "$wanted_seq" =~ ^[0-9]+$ ]] || return 1
  requests=$(sink_requests) || return 1
  [ -n "$requests" ] || return 1
  printf '%s\n' "$requests" | python3 -c '
import json
import re
import sys

index, pod, wanted_seq = sys.argv[1], sys.argv[2], int(sys.argv[3])
want = "/api/v1/" + index + "/ingest"
found = False
# Consume all input before exiting to avoid SIGPIPE under set -o pipefail.
for line in sys.stdin:
    line = line.strip()
    if not line:
        continue
    try:
        record = json.loads(line)
    except ValueError:
        continue
    if record.get("path") != want:
        continue
    for entry in (record.get("body") or "").splitlines():
        entry = entry.strip()
        if not entry:
            continue
        try:
            payload = json.loads(entry)
        except ValueError:
            continue
        k8s = payload.get("kubernetes") or {}
        if k8s.get("pod_name") != pod:
            continue
        seq = payload.get("seq")
        if type(seq) is int:
            values = [seq]
        else:
            values = [int(value) for value in re.findall(r"seq\\?\"?:?\s*(\d+)", entry)]
        if wanted_seq in values:
            found = True
sys.exit(0 if found else 1)
' "$index" "$pod" "$wanted_seq"
}

# sink_probe_seq_recovered <index> <pod> <seq>: true only when scoped attempt
# evidence shows the exact pod/index/integer sequence receiving HTTP 500 and
# then a later HTTP 200. A 200 followed by 500 is not transient recovery.
sink_probe_seq_recovered() {
  local index=$1 pod=$2 wanted_seq=$3 attempts
  [[ "$wanted_seq" =~ ^[0-9]+$ ]] || return 1
  attempts=$(sink_attempts) || return 1
  [ -n "$attempts" ] || return 1
  printf '%s\n' "$attempts" | python3 -c '
import json
import re
import sys

index, pod, wanted_seq = sys.argv[1], sys.argv[2], int(sys.argv[3])
want = "/api/v1/" + index + "/ingest"
failure_seen = False
success_seen = False
out_of_order = False
# Consume all input before exiting to avoid SIGPIPE under set -o pipefail.
for line in sys.stdin:
    line = line.strip()
    if not line:
        continue
    try:
        record = json.loads(line)
    except ValueError:
        continue
    if record.get("path") != want:
        continue
    status = record.get("status")
    for entry in (record.get("body") or "").splitlines():
        entry = entry.strip()
        if not entry:
            continue
        try:
            payload = json.loads(entry)
        except ValueError:
            continue
        k8s = payload.get("kubernetes") or {}
        if k8s.get("pod_name") != pod:
            continue
        seq = payload.get("seq")
        if type(seq) is int:
            values = [seq]
        else:
            values = [int(value) for value in re.findall(r"seq\\?\"?:?\s*(\d+)", entry)]
        if wanted_seq not in values:
            continue
        if status == 500:
            if success_seen:
                out_of_order = True
            failure_seen = True
        elif status == 200:
            success_seen = True
sys.exit(0 if failure_seen and success_seen and not out_of_order else 1)
' "$index" "$pod" "$wanted_seq"
}

sink_seq_above() {
  local current
  current=$(max_probe_seq "$1" "$2") || return 1
  [ "$current" -gt "$3" ]
}

# ------------------------------------------------------------ chart install

ensure_namespace() {
  local namespace=$1
  if ! kubectl get namespace "$namespace" > /dev/null 2>&1; then
    kubectl create namespace "$namespace" > /dev/null
  fi
}

# install_sink [fail-first-count] [exact-path]: apply the recording sink,
# optionally rejecting that many initial POSTs globally or on one exact path,
# and wait for its resulting rollout.
install_sink() {
  local fail_first=${1:-0} fail_first_path=${2:-}
  [[ "$fail_first" =~ ^[0-9]+$ ]] || fail "sink fail-first count must be a non-negative integer"
  require_e2e_env
  ensure_namespace "$FLUENTBIT_NAMESPACE"
  sed -e "s|__PYTHON_DEV_IMAGE__|${PYTHON_DEV_IMAGE}|g" \
    -e "s|__FAIL_FIRST__|${fail_first}|g" \
    -e "s|__FAIL_FIRST_PATH__|${fail_first_path}|g" \
    "$E2E_LIB_DIR/sink.yaml" \
    | kubectl apply -n "$FLUENTBIT_NAMESPACE" -f - > /dev/null
  kubectl -n "$FLUENTBIT_NAMESPACE" rollout status \
    deployment/drycc-quickwit-indexer --timeout=180s
}

install_chart() {
  require_e2e_env
  [ -n "${VERSION:-}" ] || fail "VERSION is required to install the chart"
  helm dependency build "$E2E_REPO_ROOT/charts/fluentbit" > /dev/null
  helm upgrade --install fluentbit "$E2E_REPO_ROOT/charts/fluentbit" \
    -n "$FLUENTBIT_NAMESPACE" --create-namespace \
    -f "$E2E_LIB_DIR/values.yaml" \
    --set imageTag="$VERSION" \
    --set imageRegistry="$DEV_REGISTRY" \
    --set imagePullPolicy=IfNotPresent
}

wait_fluentbit_ready() {
  kubectl -n "$FLUENTBIT_NAMESPACE" rollout status \
    daemonset/drycc-fluentbit --timeout=300s
  kubectl -n "$FLUENTBIT_NAMESPACE" wait --for=condition=Ready pod \
    -l app=drycc-fluentbit --timeout=300s
}

fluentbit_pod() {
  kubectl -n "$FLUENTBIT_NAMESPACE" get pod -l app=drycc-fluentbit \
    -o jsonpath='{.items[0].metadata.name}'
}

fluentbit_exec() {
  local pod
  pod=$(fluentbit_pod)
  [ -n "$pod" ] || fail "no fluentbit pod found in $FLUENTBIT_NAMESPACE"
  kubectl -n "$FLUENTBIT_NAMESPACE" exec "$pod" -c drycc-fluentbit -- "$@"
}

# ensure_base_install: reuse an installed release on a reused cluster, else
# run the full build/sink/chart path. Scenarios that need a cluster but not
# the install scenario are self-contained through this helper.
ensure_base_install() {
  if helm -n "$FLUENTBIT_NAMESPACE" status fluentbit > /dev/null 2>&1; then
    log "reuse installed fluentbit release in $FLUENTBIT_NAMESPACE"
    install_sink 0
    wait_fluentbit_ready
  else
    build_and_load
    install_sink 0
    install_chart
    wait_fluentbit_ready
  fi
}

installed_image_tag() {
  kubectl -n "$FLUENTBIT_NAMESPACE" get daemonset drycc-fluentbit \
    -o jsonpath='{.spec.template.spec.containers[0].image}' \
    | sed 's#.*:##'
}

# upgrade_chart [HELM_ARGS...]: upgrade the existing release with the E2E
# values, keeping the installed image tag and IfNotPresent policy. Never
# installs; upgrade scenarios run after ensure_base_install.
upgrade_chart() {
  require_e2e_env
  local tag=${VERSION:-$(installed_image_tag)}
  [ -n "$tag" ] || fail "cannot determine the installed fluentbit image tag"
  helm upgrade fluentbit "$E2E_REPO_ROOT/charts/fluentbit" \
    -n "$FLUENTBIT_NAMESPACE" \
    -f "$E2E_LIB_DIR/values.yaml" \
    --set imageTag="$tag" \
    --set imageRegistry="$DEV_REGISTRY" \
    --set imagePullPolicy=IfNotPresent \
    "$@"
}

restart_fluentbit() {
  kubectl -n "$FLUENTBIT_NAMESPACE" rollout restart daemonset/drycc-fluentbit
  wait_fluentbit_ready
}

fluentbit_pod_uid() {
  local pod
  pod=$(fluentbit_pod)
  [ -n "$pod" ] || return 1
  kubectl -n "$FLUENTBIT_NAMESPACE" get pod "$pod" \
    -o jsonpath='{.metadata.uid}'
}

fluentbit_pod_changed() {
  local old=$1 current
  current=$(fluentbit_pod_uid) || return 1
  [ -n "$current" ] && [ "$current" != "$old" ]
}

dump_diagnostics() {
  [ "${E2E_NO_DIAGNOSTICS:-0}" = "1" ] && return 0
  trap - ERR
  set +e
  local dir="$E2E_TMP/diagnostics"
  mkdir -p "$dir"
  printf '\n===== diagnostics (%s) =====\n' "$dir" >&2
  if [ -n "${CLUSTER:-}" ] && command -v kubectl > /dev/null 2>&1 \
    && [ -f "${KUBECONFIG:-}" ]; then
    kubectl get nodes -o wide > "$dir/nodes.txt" 2>&1
    tail -n 20 "$dir/nodes.txt" >&2
    kubectl -n "$FLUENTBIT_NAMESPACE" get pods,deploy,ds,svc,endpoints -o wide \
      > "$dir/namespace-resources.txt" 2>&1
    kubectl -n "$FLUENTBIT_NAMESPACE" logs -l app=drycc-fluentbit \
      --all-containers --tail=100 > "$dir/fluentbit-logs.txt" 2>&1
    kubectl -n "$FLUENTBIT_NAMESPACE" logs -l app=drycc-fluentbit \
      --previous --tail=100 > "$dir/fluentbit-previous-logs.txt" 2>&1
    kubectl -n "$FLUENTBIT_NAMESPACE" logs deployment/drycc-quickwit-indexer \
      --tail=100 > "$dir/sink-logs.txt" 2>&1
    kubectl -n "$FLUENTBIT_NAMESPACE" exec deployment/drycc-quickwit-indexer \
      -- cat /data/requests.jsonl > "$dir/requests.jsonl" 2>&1
    kubectl -n "$FLUENTBIT_NAMESPACE" get events --sort-by=.lastTimestamp \
      > "$dir/events.txt" 2>&1
    tail -n 20 "$dir/namespace-resources.txt" >&2
    tail -n 20 "$dir/events.txt" >&2
  fi
}

cleanup() {
  set +e
  if [ "${E2E_KEEP:-0}" != "1" ] && [ "${E2E_REUSE:-0}" != "1" ] \
    && [ -n "${CLUSTER:-}" ]; then
    # Delete only the cluster this run created; never `kind delete clusters`.
    kind delete cluster --name "$CLUSTER" --kubeconfig "${KUBECONFIG:-}" 2> /dev/null
    # Remove only a kubeconfig this harness created under $E2E_TMP; an
    # inherited KUBECONFIG belongs to the developer and must survive.
    case "${KUBECONFIG:-}" in
      "$E2E_TMP"/*) rm -f "$KUBECONFIG" ;;
    esac
  fi
  if [ "${E2E_KEEP:-0}" != "1" ] && [ "${E2E_TMP_OWNED:-0}" = "1" ] \
    && [ -n "${E2E_TMP:-}" ]; then
    rm -rf "$E2E_TMP"
  fi
}