#!/usr/bin/env bash
# Fluentbit component E2E orchestrator (kind).
#
# Usage:
#   _tests/fluentbit-e2e.sh --list
#   _tests/fluentbit-e2e.sh [--only <scenario>]
#
# Environment:
#   PROFILE=core|extended  scenario profile (default: core)
#   E2E_REUSE=1            reuse the fixed development kind cluster
#   E2E_KEEP=1             keep the cluster and artifacts after the run
#   E2E_ONLY=<scenario>    run one scenario
#   VERSION                fluentbit image tag (default: e2e-<sha>-<epoch>)
#   DEV_REGISTRY           registry injected by Woodpecker (required)
#   CODENAME               base image codename injected by Woodpecker (required)
#   PYTHON_DEV_IMAGE       preloaded python-dev image
#                          (default: ${DEV_REGISTRY}/drycc/python-dev:latest)
#
# Scenario names use hyphens everywhere the user sees them; they map to
# scenario_<underscored> shell functions below.
set -Eeuo pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
REPO_ROOT=$(cd "$SCRIPT_DIR/.." && pwd)
# shellcheck source=/dev/null
source "$SCRIPT_DIR/e2e_lib.sh"

PROFILE=${PROFILE:-core}
E2E_REUSE=${E2E_REUSE:-0}
E2E_KEEP=${E2E_KEEP:-0}
E2E_ONLY=${E2E_ONLY:-}
export REPO_ROOT PROFILE E2E_REUSE E2E_KEEP E2E_ONLY

CORE_SCENARIOS=(install ship routing)
EXTENDED_SCENARIOS=(prefix restart retry)

usage() {
  cat << EOF
Usage: $0 [--list] [--only <scenario>] [--help]

Profiles:
  PROFILE=core       ${CORE_SCENARIOS[*]} (default)
  PROFILE=extended   ${CORE_SCENARIOS[*]} ${EXTENDED_SCENARIOS[*]}

Environment:
  E2E_REUSE=1   reuse the fixed cluster drycc-fluentbit-e2e-dev
  E2E_KEEP=1    keep the cluster and diagnostics after the run
  E2E_ONLY=...       run a single scenario
  VERSION=...        image tag to build and install
  DEV_REGISTRY=...   registry injected by Woodpecker (required)
  CODENAME=...       base image codename injected by Woodpecker (required)
EOF
}

list_scenarios() {
  local scenario
  for scenario in "${CORE_SCENARIOS[@]}"; do
    printf '%s\n' "$scenario"
  done
  if [ "$PROFILE" = "extended" ]; then
    for scenario in "${EXTENDED_SCENARIOS[@]}"; do
      printf '%s\n' "$scenario"
    done
  fi
}

remove_owned_tmp() {
  if [ "${E2E_TMP_OWNED:-0}" = "1" ]; then
    rm -rf "$E2E_TMP"
  fi
}

while [ $# -gt 0 ]; do
  case "$1" in
    --list)
      list_scenarios
      remove_owned_tmp
      exit 0
      ;;
    --help | -h)
      usage
      remove_owned_tmp
      exit 0
      ;;
    --only)
      shift
      [ $# -gt 0 ] || { usage >&2; exit 2; }
      E2E_ONLY=$1
      ;;
    --only=*)
      E2E_ONLY=${1#*=}
      ;;
    *)
      printf 'unknown argument: %s\n' "$1" >&2
      usage >&2
      exit 2
      ;;
  esac
  shift
done

if [ "$PROFILE" = "extended" ]; then
  SCENARIOS=("${CORE_SCENARIOS[@]}" "${EXTENDED_SCENARIOS[@]}")
else
  SCENARIOS=("${CORE_SCENARIOS[@]}")
fi

if [ -n "$E2E_ONLY" ]; then
  found=0
  for scenario in "${SCENARIOS[@]}"; do
    if [ "$scenario" = "$E2E_ONLY" ]; then
      found=1
    fi
  done
  if [ "$found" != "1" ]; then
    printf 'unknown scenario: %s\n' "$E2E_ONLY" >&2
    printf 'available: %s\n' "${SCENARIOS[*]}" >&2
    remove_owned_tmp
    exit 2
  fi
fi

CLUSTER=${CLUSTER:-$(e2e_cluster_name)}
if [ "$E2E_REUSE" = "1" ]; then
  mkdir -p "$HOME/.cache/drycc-fluentbit-e2e"
  export KUBECONFIG=${KUBECONFIG:-$HOME/.cache/drycc-fluentbit-e2e/kubeconfig-$CLUSTER}
else
  export KUBECONFIG=${KUBECONFIG:-$E2E_TMP/kubeconfig}
fi
export CLUSTER KUBECONFIG
export PATH="$E2E_TMP/bin:$PATH"

run_scenario() {
  local name=$1 fn
  fn="scenario_${name//-/_}"
  if ! declare -F "$fn" > /dev/null; then
    printf 'scenario not implemented: %s\n' "$name" >&2
    exit 2
  fi
  log "scenario: $name"
  "$fn"
  log "scenario passed: $name"
}

# Scenario bodies are filled in by the tasks that own them. Declaring them
# here keeps --only validation and the orchestrator shape stable.
scenario_install() {
  build_and_load
  install_sink
  install_chart
  wait_fluentbit_ready

  log "assert the quickwit plugin shared object is installed"
  fluentbit_exec sh -c 'test -s /opt/drycc/fluent-bit/lib/out_quickwit.so' \
    || fail "out_quickwit.so is missing or empty in the fluentbit pod"

  log "assert fluent-bit runs in the pod"
  # kubectl exec bypasses the entrypoint's install-stack PATH, so call the
  # binary by its absolute install-stack path.
  fluentbit_exec /opt/drycc/fluent-bit/bin/fluent-bit --version > /dev/null \
    || fail "fluent-bit --version failed in the pod"

  log "assert the rendered config carries the chart output contract"
  fluentbit_exec sh -c \
    'grep -Eq "^[[:space:]]*Index_Name[[:space:]]+logs-" /opt/drycc/fluent-bit/etc/fluent-bit/fluent-bit.conf' \
    || fail "rendered Index_Name template is missing"
  fluentbit_exec sh -c \
    'grep -Eq "^[[:space:]]*Base_URL[[:space:]]+http://drycc-quickwit-indexer:7280[[:space:]]*$" /opt/drycc/fluent-bit/etc/fluent-bit/fluent-bit.conf' \
    || fail "rendered Base_URL is missing"
  fluentbit_exec sh -c \
    'grep -Eq "^[[:space:]]*Path[[:space:]]+/opt/drycc/fluent-bit/lib/out_quickwit[.]so[[:space:]]*$" /opt/drycc/fluent-bit/etc/fluent-bit/plugins.conf' \
    || fail "rendered plugin path is missing"

  log "assert the chart NAMESPACE env is present"
  # The script expands $NAMESPACE in the pod, not on the host.
  # shellcheck disable=SC2016
  fluentbit_exec sh -c 'test -n "$NAMESPACE"' \
    || fail "NAMESPACE env is missing in the fluentbit pod"

  log "assert the fluent-bit process is running"
  # shellcheck disable=SC2016
  fluentbit_exec sh -c \
    'for f in /proc/[0-9]*/comm; do grep -qx fluent-bit "$f" 2>/dev/null && exit 0; done; exit 1' \
    || fail "fluent-bit process is not running"
}

scenario_ship() {
  ensure_base_install
  apply_log_producer e2e-logs
  local pod index=logs-e2e-logs fallback="logs-${FLUENTBIT_NAMESPACE}"
  pod=$(producer_pod e2e-logs)
  wait_for 120 sink_has_record "$index" "$pod" \
    || fail "no ingest request for $index and probe $pod"
  assert_ship_contract "$index" e2e-logs "$pod"
  if sink_has_record "$fallback" "$pod"; then
    fail "probe $pod was also routed to the fallback index $fallback"
  fi
  delete_log_producer e2e-logs
}

scenario_routing() {
  ensure_base_install
  apply_log_producer e2e-logs
  apply_log_producer e2e-logs-two
  local pod_one pod_two index_one=logs-e2e-logs index_two=logs-e2e-logs-two
  pod_one=$(producer_pod e2e-logs)
  pod_two=$(producer_pod e2e-logs-two)
  wait_for 120 sink_has_record "$index_one" "$pod_one" \
    || fail "no ingest request for $index_one and probe $pod_one"
  wait_for 120 sink_has_record "$index_two" "$pod_two" \
    || fail "no ingest request for $index_two and probe $pod_two"
  assert_ship_contract "$index_one" e2e-logs "$pod_one"
  assert_ship_contract "$index_two" e2e-logs-two "$pod_two"
  if sink_has_record "$index_one" "$pod_two"; then
    fail "probe $pod_two leaked into $index_one"
  fi
  if sink_has_record "$index_two" "$pod_one"; then
    fail "probe $pod_one leaked into $index_two"
  fi
  delete_log_producer e2e-logs
  delete_log_producer e2e-logs-two
}
scenario_prefix() {
  ensure_base_install
  upgrade_chart --set quickwit.logIndexPrefix=app-
  restart_fluentbit

  apply_log_producer e2e-logs-prefix
  local pod index=app-e2e-logs-prefix
  pod=$(producer_pod e2e-logs-prefix)
  wait_for 120 sink_has_record "$index" "$pod" \
    || fail "no ingest request for $index and probe $pod"
  assert_ship_contract "$index" e2e-logs-prefix "$pod"
  delete_log_producer e2e-logs-prefix

  log "revert the index prefix to the chart default"
  upgrade_chart
  restart_fluentbit
  apply_log_producer e2e-logs-rollback
  local pod_two index_two=logs-e2e-logs-rollback
  pod_two=$(producer_pod e2e-logs-rollback)
  wait_for 120 sink_has_record "$index_two" "$pod_two" \
    || fail "no ingest request for $index_two and probe $pod_two"
  assert_ship_contract "$index_two" e2e-logs-rollback "$pod_two"
  delete_log_producer e2e-logs-rollback
}

scenario_restart() {
  ensure_base_install
  apply_log_producer e2e-logs
  local pod index=logs-e2e-logs before_uid before_seq after_uid after_seq
  pod=$(producer_pod e2e-logs)
  wait_for 120 sink_has_record "$index" "$pod" \
    || fail "no ingest request for $index and probe $pod"
  before_seq=$(max_probe_seq "$index" "$pod") \
    || fail "no probe seq before the restart"
  before_uid=$(fluentbit_pod_uid) \
    || fail "could not read the fluentbit pod uid"
  log "replace the fluentbit pod (uid $before_uid, seq $before_seq)"
  kubectl -n "$FLUENTBIT_NAMESPACE" delete pod -l app=drycc-fluentbit --wait=false
  wait_for 180 fluentbit_pod_changed "$before_uid" \
    || fail "the fluentbit pod was not replaced"
  wait_fluentbit_ready
  after_uid=$(fluentbit_pod_uid) \
    || fail "could not read the new fluentbit pod uid"
  [ "$after_uid" != "$before_uid" ] \
    || fail "the fluentbit pod uid did not change after replacement"
  wait_for 180 sink_seq_above "$index" "$pod" "$before_seq" \
    || fail "no probe seq above $before_seq after the pod replacement"
  after_seq=$(max_probe_seq "$index" "$pod") \
    || fail "no probe seq after the pod replacement"
  [ "$after_seq" -gt "$before_seq" ] \
    || fail "probe seq did not advance after the pod replacement"
  assert_ship_contract "$index" e2e-logs "$pod"
  delete_log_producer e2e-logs
}

scenario_retry() {
  ensure_base_install
  local index=logs-e2e-logs-retry
  install_sink 2 "/api/v1/$index/ingest"
  apply_log_producer e2e-logs-retry
  local pod collector_pod restart_count
  pod=$(producer_pod e2e-logs-retry)
  wait_for 180 sink_probe_seq_recovered "$index" "$pod" 1 \
    || fail "probe sequence 1 did not receive HTTP 500 and then recover with HTTP 200"
  sink_has_probe_seq "$index" "$pod" 1 \
    || fail "probe sequence 1 was not delivered after the injected sink failures"
  assert_ship_contract "$index" e2e-logs-retry "$pod"
  collector_pod=$(fluentbit_pod)
  restart_count=$(kubectl -n "$FLUENTBIT_NAMESPACE" get pod "$collector_pod" \
    -o jsonpath='{.status.containerStatuses[?(@.name=="drycc-fluentbit")].restartCount}')
  [ "$restart_count" = "0" ] \
    || fail "fluentbit container restarted during transient sink recovery"
  delete_log_producer e2e-logs-retry
}

trap 'dump_diagnostics; exit 1' ERR
trap cleanup EXIT

prepare_environment
if [ -n "$E2E_ONLY" ]; then
  run_scenario "$E2E_ONLY"
else
  for scenario in "${SCENARIOS[@]}"; do
    run_scenario "$scenario"
  done
fi
log "all scenarios passed"