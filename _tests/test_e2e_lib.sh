#!/usr/bin/env bash
# Fake-binary unit tests for the fluentbit E2E harness.
#
# These tests never create a kind cluster, build an image, or touch the host's
# tools. Each check runs in a subshell with a fake bin directory first on PATH
# so the harness can be exercised deterministically.
set -uo pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
LIB="$SCRIPT_DIR/e2e_lib.sh"
HARNESS="$SCRIPT_DIR/fluentbit-e2e.sh"

FAILURES=0
PASSES=0
TMP=$(mktemp -d -t fluentbit-e2e-unit.XXXXXX)
trap 'rm -rf "$TMP"' EXIT

pass() {
  PASSES=$((PASSES + 1))
  printf 'ok - %s\n' "$1"
}

fail_test() {
  printf 'not ok - %s\n' "$1" >&2
  FAILURES=$((FAILURES + 1))
}

make_fakes() {
  local dir=$1
  mkdir -p "$dir"
  cat > "$dir/kind" <<'EOF'
#!/usr/bin/env bash
printf 'kind %s\n' "$*" >> "${FAKE_LOG:-/dev/null}"
case "${1:-}" in
  version) printf 'kind v0.33.0\n' ;;
  get) printf '%s\n' "${FAKE_KIND_CLUSTERS:-}" ;;
  *) exit 0 ;;
esac
EOF
  cat > "$dir/helm" <<'EOF'
#!/usr/bin/env bash
printf 'helm %s\n' "$*" >> "${FAKE_LOG:-/dev/null}"
if [ "${1:-}" = "version" ]; then
  printf '%s\n' "${FAKE_HELM_VERSION:-v3.22.1}"
fi
exit 0
EOF
  cat > "$dir/kubectl" <<'EOF'
#!/usr/bin/env bash
printf 'kubectl %s\n' "$*" >> "${FAKE_LOG:-/dev/null}"
if [ "${1:-}" = "version" ]; then
  printf 'Client Version: v1.36.1\n'
fi
if printf '%s' "$*" | grep -Fq 'get daemonset'; then
  printf 'registry.example.test/drycc/fluentbit:live-tag'
fi
if printf '%s' "$*" | grep -Fq 'apply' \
  && printf '%s' "$*" | grep -Fq -- '-f -'; then
  cat > "${FAKE_STDIN_LOG:-/dev/null}"
fi
exit 0
EOF
  cat > "$dir/podman" <<'EOF'
#!/usr/bin/env bash
printf 'podman %s\n' "$*" >> "${FAKE_LOG:-/dev/null}"
case "$*" in
  "info --format {{.Host.Security.Rootless}}") printf 'true\n' ;;
  "info --format {{.Host.CgroupsVersion}}" | "info --format {{.Host.CgroupVersion}}") printf 'v2\n' ;;
  version*) printf 'podman version 5.8.1\n' ;;
  exec*crictl*inspecti*)
    ref=${!#}
    want=${FAKE_CRICTL_IMAGES:-registry.example.test/drycc/fluentbit:test-version registry.example.test/drycc/python-dev:latest}
    for candidate in $want; do
      [ "$candidate" = "$ref" ] && exit 0
    done
    exit 1
    ;;
esac
exit 0
EOF
  cat > "$dir/make" <<'EOF'
#!/usr/bin/env bash
printf 'make %s\n' "$*" >> "${FAKE_LOG:-/dev/null}"
exit 0
EOF
  cat > "$dir/git" <<'EOF'
#!/usr/bin/env bash
printf 'git %s\n' "$*" >> "${FAKE_LOG:-/dev/null}"
printf 'abc1234\n'
EOF
  chmod +x "$dir"/*
}

FAKE_BIN="$TMP/bin"
make_fakes "$FAKE_BIN"

# A second bin directory with every tool except kind, for the missing-tool test.
FAKE_NO_KIND="$TMP/bin-no-kind"
make_fakes "$FAKE_NO_KIND"
rm -f "$FAKE_NO_KIND/kind"

test_cluster_name_reuse() {
  local name
  name=$(E2E_REUSE=1 E2E_TMP="$TMP/name-reuse" bash -c "source '$LIB'; e2e_cluster_name")
  if [ "$name" = "drycc-fluentbit-e2e-dev" ]; then
    pass "cluster_name_reuse"
  else
    fail_test "cluster_name_reuse (got '$name')"
  fi
}

test_cluster_name_unique() {
  local name
  name=$(E2E_REUSE=0 E2E_TMP="$TMP/name-unique" bash -c "source '$LIB'; e2e_cluster_name")
  if [[ $name =~ ^drycc-fluentbit-e2e-[0-9]+-[0-9]+$ ]] \
    && [ "$name" != "drycc-fluentbit-e2e-dev" ]; then
    pass "cluster_name_unique"
  else
    fail_test "cluster_name_unique (got '$name')"
  fi
}

test_missing_tool_fails() {
  local out rc
  out=$(PATH="$FAKE_NO_KIND:/usr/bin:/bin" E2E_NO_DIAGNOSTICS=1 \
    E2E_TMP="$TMP/missing" CLUSTER=test-cluster KUBECONFIG="$TMP/missing/kubeconfig" \
    bash -c "source '$LIB'; setup_kind" 2>&1)
  rc=$?
  if [ "$rc" -ne 0 ] && printf '%s' "$out" | grep -Fq "kind"; then
    pass "missing_tool_fails"
  else
    fail_test "missing_tool_fails (rc=$rc out='$out')"
  fi
}

run_setup_with_helm() {
  local version=$1
  mkdir -p "$TMP/helm-$version"
  PATH="$FAKE_BIN:/usr/bin:/bin" \
    E2E_REUSE=1 E2E_NO_DIAGNOSTICS=1 E2E_TMP="$TMP/helm-$version" \
    KUBECONFIG="$TMP/helm-$version/kubeconfig" \
    CLUSTER=drycc-fluentbit-e2e-dev FAKE_KIND_CLUSTERS=drycc-fluentbit-e2e-dev \
    FAKE_HELM_VERSION="$version" \
    bash -c "source '$LIB'; setup_kind" 2>&1
}

test_helm_v3_accepted() {
  local out rc
  out=$(run_setup_with_helm v3.22.1)
  rc=$?
  if [ "$rc" -eq 0 ]; then pass "helm_v3_accepted"; else fail_test "helm_v3_accepted (out='$out')"; fi
}

test_helm_v4_accepted() {
  local out rc
  out=$(run_setup_with_helm v4.2.0)
  rc=$?
  if [ "$rc" -eq 0 ]; then pass "helm_v4_accepted"; else fail_test "helm_v4_accepted (out='$out')"; fi
}

test_helm_v2_rejected() {
  local out rc
  out=$(run_setup_with_helm v2.17.0)
  rc=$?
  if [ "$rc" -ne 0 ] && printf '%s' "$out" | grep -Fq "helm v3 or v4 required"; then
    pass "helm_v2_rejected"
  else
    fail_test "helm_v2_rejected (rc=$rc out='$out')"
  fi
}

test_cleanup_preserves_inherited_kubeconfig() {
  local outer="$TMP/inherited" owned="$TMP/owned" log="$TMP/cleanup.log"
  mkdir -p "$outer" "$owned"
  : > "$outer/kubeconfig"
  : > "$log"
  # shellcheck disable=SC2030,SC2031
  (
    export PATH="$FAKE_BIN:/usr/bin:/bin" FAKE_LOG="$log"
    export E2E_TMP="$owned" KUBECONFIG="$outer/kubeconfig" CLUSTER=owned-cluster
    export E2E_REUSE=0 E2E_KEEP=0 E2E_NO_DIAGNOSTICS=1
    # shellcheck source=/dev/null
    source "$LIB"
    cleanup
  )
  if [ -f "$outer/kubeconfig" ]; then
    pass "cleanup_preserves_inherited_kubeconfig"
  else
    fail_test "cleanup_preserves_inherited_kubeconfig"
  fi
}

test_cleanup_never_blanket_deletes() {
  local owned="$TMP/owned-blanket" log="$TMP/blanket.log"
  mkdir -p "$owned"
  : > "$log"
  # shellcheck disable=SC2030,SC2031
  (
    export PATH="$FAKE_BIN:/usr/bin:/bin" FAKE_LOG="$log"
    export E2E_TMP="$owned" KUBECONFIG="$owned/kubeconfig" CLUSTER=owned-cluster
    export E2E_REUSE=0 E2E_KEEP=0 E2E_NO_DIAGNOSTICS=1
    # shellcheck source=/dev/null
    source "$LIB"
    cleanup
  )
  if ! grep -Fq "delete clusters" "$log" \
    && grep -Fq "kind delete cluster --name owned-cluster" "$log"; then
    pass "cleanup_never_blanket_deletes"
  else
    fail_test "cleanup_never_blanket_deletes (log: $(tr '\n' '|' < "$log"))"
  fi
}

test_list_core() {
  local out
  out=$(PATH="$FAKE_BIN:/usr/bin:/bin" E2E_KEEP=1 bash "$HARNESS" --list 2> /dev/null)
  if [ "$out" = $'install\nship\nrouting' ]; then
    pass "list_core"
  else
    fail_test "list_core (got '$out')"
  fi
}

test_list_extended() {
  local out
  out=$(PROFILE=extended PATH="$FAKE_BIN:/usr/bin:/bin" E2E_KEEP=1 \
    bash "$HARNESS" --list 2> /dev/null)
  if [ "$out" = $'install\nship\nrouting\nprefix\nrestart\nretry' ]; then
    pass "list_extended"
  else
    fail_test "list_extended (got '$out')"
  fi
}

test_unknown_only_exit_2() {
  local rc
  PATH="$FAKE_BIN:/usr/bin:/bin" E2E_KEEP=1 bash "$HARNESS" --only nope \
    > /dev/null 2>&1
  rc=$?
  if [ "$rc" -eq 2 ]; then
    pass "unknown_only_exit_2"
  else
    fail_test "unknown_only_exit_2 (rc=$rc)"
  fi
}

test_sink_manifest() {
  local file="$SCRIPT_DIR/sink.yaml" ok=1
  grep -Eq '^kind: Deployment$' "$file" || ok=0
  grep -Eq '^kind: Service$' "$file" || ok=0
  grep -Fq 'name: drycc-quickwit-indexer' "$file" || ok=0
  grep -Eq '^  - name: http$' "$file" || ok=0
  grep -Eq '^    port: 7280$' "$file" || ok=0
  grep -Fq 'imagePullPolicy: IfNotPresent' "$file" || ok=0
  grep -Fq 'mountPath: /data' "$file" || ok=0
  grep -Fq 'emptyDir: {}' "$file" || ok=0
  grep -Fq 'path: /__healthz' "$file" || ok=0
  grep -Fq '__PYTHON_DEV_IMAGE__' "$file" || ok=0
  grep -Fq 'requests.jsonl' "$file" || ok=0
  grep -Fq 'attempts.jsonl' "$file" || ok=0
  grep -Fq 'name: FAIL_FIRST' "$file" || ok=0
  grep -Fq 'value: "__FAIL_FIRST__"' "$file" || ok=0
  grep -Fq 'name: FAIL_FIRST_PATH' "$file" || ok=0
  grep -Fq 'value: "__FAIL_FIRST_PATH__"' "$file" || ok=0
  if grep -Fq 'kind: Secret' "$file"; then
    ok=0
  fi
  if [ "$ok" = "1" ]; then
    pass "sink_manifest"
  else
    fail_test "sink_manifest"
  fi
}

test_sink_fault_injection() {
  local out rc
  out=$(python3 - "$SCRIPT_DIR/sink.yaml" "$TMP" 2>&1 <<'PY'
import http.client
import importlib.util
import json
import os
from pathlib import Path
import sys
import threading

manifest_path, tmp = sys.argv[1:3]
lines = Path(manifest_path).read_text(encoding="utf-8").splitlines(keepends=True)
start = next(i for i, line in enumerate(lines) if line.strip() == "sink.py: |") + 1
block = []
for line in lines[start:]:
    if line.startswith("    "):
        block.append(line[4:])
    elif not line.strip():
        block.append("\n")
    else:
        break
script = Path(tmp) / "sink-under-test.py"
script.write_text("".join(block), encoding="utf-8")
os.environ["FAIL_FIRST"] = "2"


def load_sink(name, fail_first_path):
    if fail_first_path is None:
        os.environ.pop("FAIL_FIRST_PATH", None)
    else:
        os.environ["FAIL_FIRST_PATH"] = fail_first_path
    spec = importlib.util.spec_from_file_location(name, script)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    module.DATA = str(Path(tmp) / (name + "-requests.jsonl"))
    module.ATTEMPTS = str(Path(tmp) / (name + "-attempts.jsonl"))
    return module


def send_requests(module, calls):
    server = module.ThreadingHTTPServer(("127.0.0.1", 0), module.Handler)
    thread = threading.Thread(target=server.serve_forever, daemon=True)
    thread.start()
    statuses = []
    try:
        for path, payload in calls:
            connection = http.client.HTTPConnection("127.0.0.1", server.server_port, timeout=5)
            try:
                connection.request("POST", path, body=payload)
                response = connection.getresponse()
                statuses.append(response.status)
                response.read()
            finally:
                connection.close()
    finally:
        server.shutdown()
        server.server_close()
        thread.join(timeout=5)
    return statuses


def read_records(path):
    if not Path(path).exists():
        return []
    return [json.loads(line) for line in Path(path).read_text(encoding="utf-8").splitlines()]


scoped_path = "/api/v1/logs-e2e-logs-retry/ingest"
scoped = load_sink("fluentbit_e2e_sink_scoped", scoped_path)
calls = [
    ("/api/v1/logs-unrelated/ingest", b"unrelated-before\n"),
    (scoped_path, b"first\n"),
    ("/api/v1/logs-unrelated/ingest", b"unrelated-between\n"),
    (scoped_path, b"second\n"),
    ("/api/v1/logs-other/ingest", b"other\n"),
    (scoped_path, b"third\n"),
]
statuses = send_requests(scoped, calls)
if statuses != [200, 500, 200, 500, 200, 200]:
    raise SystemExit("unrelated paths consumed scoped failures: %r" % (statuses,))
records = read_records(scoped.DATA)
if [record.get("body") for record in records] != [
    "unrelated-before\n", "unrelated-between\n", "other\n", "third\n",
]:
    raise SystemExit("successful-request recording changed: %r" % (records,))
attempts = read_records(scoped.ATTEMPTS)
if [record.get("status") for record in attempts] != [500, 500, 200]:
    raise SystemExit("scoped attempt statuses are incomplete: %r" % (attempts,))
if [record.get("path") for record in attempts] != [scoped_path] * 3:
    raise SystemExit("attempt log contains a non-scoped path: %r" % (attempts,))
if [record.get("body") for record in attempts] != ["first\n", "second\n", "third\n"]:
    raise SystemExit("attempt log did not preserve synthetic request bodies: %r" % (attempts,))

large_body = b"x" * (64 * 1024 + 100)
if send_requests(scoped, [(scoped_path, large_body)]) != [200]:
    raise SystemExit("bounded-attempt probe did not succeed")
attempts = read_records(scoped.ATTEMPTS)
if len(attempts[-1].get("body", "")) != 64 * 1024:
    raise SystemExit("attempt body was not capped at 65536 bytes")
records = read_records(scoped.DATA)
if records[-1].get("body") != large_body.decode("utf-8"):
    raise SystemExit("attempt bounding truncated the successful-request record")

unscoped = load_sink("fluentbit_e2e_sink_unscoped", None)
default_calls = [
    ("/api/v1/one/ingest", b"first\n"),
    ("/api/v1/two/ingest", b"second\n"),
    ("/api/v1/three/ingest", b"third\n"),
]
if send_requests(unscoped, default_calls) != [500, 500, 200]:
    raise SystemExit("default global fail-first behavior changed")
default_records = read_records(unscoped.DATA)
if len(default_records) != 1 or default_records[0].get("body") != "third\n":
    raise SystemExit("default successful-only recording changed: %r" % (default_records,))
if read_records(unscoped.ATTEMPTS):
    raise SystemExit("unscoped mode must not create scoped attempt metadata")
PY
  )
  rc=$?
  if [ "$rc" -eq 0 ]; then
    pass "sink_fault_injection"
  else
    fail_test "sink_fault_injection (rc=$rc out='$out')"
  fi
}

test_values_manifest() {
  local file="$SCRIPT_DIR/values.yaml"
  if grep -Eq '^flush: 1$' "$file" && ! grep -Fq 'imagePullPolicy' "$file"; then
    pass "values_manifest"
  else
    fail_test "values_manifest"
  fi
}

test_install_chart_command() {
  local log="$TMP/install-chart.log" dir="$TMP/install-chart" ok=1
  mkdir -p "$dir"
  : > "$log"
  # shellcheck disable=SC2030,SC2031
  (
    export PATH="$FAKE_BIN:/usr/bin:/bin" FAKE_LOG="$log"
    export E2E_TMP="$dir" E2E_TMP_OWNED=0 E2E_NO_DIAGNOSTICS=1
    export VERSION=test-version FLUENTBIT_NAMESPACE=drycc-fluentbit
    export DEV_REGISTRY=registry.example.test CODENAME=test-codename
    # shellcheck source=/dev/null
    source "$LIB"
    install_chart
  )
  grep -Fq 'helm dependency build' "$log" || ok=0
  grep -Fq 'helm upgrade --install fluentbit' "$log" || ok=0
  grep -Fq -- '--set imageTag=test-version' "$log" || ok=0
  grep -Fq -- '--set imageRegistry=registry.example.test' "$log" || ok=0
  grep -Fq -- '--set imagePullPolicy=IfNotPresent' "$log" || ok=0
  grep -Fq -- '-n drycc-fluentbit' "$log" || ok=0
  if [ "$ok" = "1" ]; then
    pass "install_chart_command"
  else
    fail_test "install_chart_command ($(tr '\n' '|' < "$log"))"
  fi
}

test_base_install_sink_explicit_zero() {
  local dir="$TMP/base-install-sink-zero" actual
  local log="$dir/sink-args.log"
  mkdir -p "$dir"
  : > "$log"
  # Function doubles are invoked indirectly by ensure_base_install.
  # shellcheck disable=SC2030,SC2031,SC2317,SC2329
  (
    export E2E_TMP="$dir" E2E_TMP_OWNED=0 E2E_NO_DIAGNOSTICS=1
    export FLUENTBIT_NAMESPACE=drycc-fluentbit
    # shellcheck source=/dev/null
    source "$LIB"
    helm() {
      [ "$HELM_RELEASE_INSTALLED" = "1" ]
    }
    build_and_load() { :; }
    install_chart() { :; }
    wait_fluentbit_ready() { :; }
    install_sink() {
      printf '%s:%s\n' "$#" "${1:-unset}" >> "$log"
    }
    HELM_RELEASE_INSTALLED=1
    ensure_base_install > /dev/null
    HELM_RELEASE_INSTALLED=0
    ensure_base_install > /dev/null
  )
  actual=$(cat "$log")
  if [ "$actual" = $'1:0\n1:0' ]; then
    pass "base_install_sink_explicit_zero"
  else
    fail_test "base_install_sink_explicit_zero (got '$(tr '\n' '|' < "$log")')"
  fi
}

test_install_chart_requires_version() {
  local out rc
  out=$(env -u VERSION PATH="$FAKE_BIN:/usr/bin:/bin" FAKE_LOG=/dev/null \
    E2E_NO_DIAGNOSTICS=1 E2E_TMP="$TMP/install-chart-noversion" \
    E2E_TMP_OWNED=0 FLUENTBIT_NAMESPACE=drycc-fluentbit \
    DEV_REGISTRY=registry.example.test CODENAME=test-codename \
    bash -c "source '$LIB'; install_chart" 2>&1)
  rc=$?
  if [ "$rc" -ne 0 ] && printf '%s' "$out" | grep -Fq 'VERSION is required'; then
    pass "install_chart_requires_version"
  else
    fail_test "install_chart_requires_version (rc=$rc out='$out')"
  fi
}

test_build_and_load_command() {
  local log="$TMP/build.log" dir="$TMP/build" ok=1
  mkdir -p "$dir"
  : > "$log"
  # shellcheck disable=SC2030,SC2031
  (
    export PATH="$FAKE_BIN:/usr/bin:/bin" FAKE_LOG="$log"
    export E2E_TMP="$dir" E2E_TMP_OWNED=0 E2E_NO_DIAGNOSTICS=1
    export VERSION=test-version CODENAME=test-codename CLUSTER=test-cluster
    export DEV_REGISTRY=registry.example.test
    # shellcheck source=/dev/null
    source "$LIB"
    build_and_load
  )
  grep -Fq 'make -C' "$log" || ok=0
  grep -Fq 'podman-build' "$log" || ok=0
  grep -Fq 'DRYCC_REGISTRY=registry.example.test' "$log" || ok=0
  grep -Fq 'VERSION=test-version' "$log" || ok=0
  grep -Fq 'CODENAME=test-codename' "$log" || ok=0
  grep -Fq 'kind load image-archive' "$log" || ok=0
  if [ "$ok" = "1" ]; then
    pass "build_and_load_command"
  else
    fail_test "build_and_load_command ($(tr '\n' '|' < "$log"))"
  fi
}

test_preloaded_images_failure() {
  local out rc
  out=$(PATH="$FAKE_BIN:/usr/bin:/bin" \
    FAKE_CRICTL_IMAGES="registry.example.test/drycc/fluentbit:test-version" \
    E2E_NO_DIAGNOSTICS=1 E2E_TMP="$TMP/preload" E2E_TMP_OWNED=0 \
    CLUSTER=test-cluster FAKE_LOG=/dev/null \
    bash -c "source '$LIB'; assert_preloaded_images registry.example.test/drycc/fluentbit:test-version registry.example.test/drycc/python-dev:latest" 2>&1)
  rc=$?
  if [ "$rc" -ne 0 ] && printf '%s' "$out" | grep -Fq 'was not preloaded'; then
    pass "preloaded_images_failure"
  else
    fail_test "preloaded_images_failure (rc=$rc out='$out')"
  fi
}

write_sink_fixture() {
  local file=$1 timestamp=$2 pod=$3 namespace=$4
  python3 - "$file" "$timestamp" "$pod" "$namespace" <<'PY'
import json
import sys

path, timestamp, pod, namespace = sys.argv[1:5]
body = json.dumps({
    "kubernetes": {"namespace_name": namespace, "pod_name": pod},
    "timestamp": timestamp,
    "message": "fluentbit-e2e-probe",
}) + "\n"
record = {"path": "/api/v1/logs-e2e-logs/ingest", "body": body}
with open(path, "w", encoding="utf-8") as stream:
    stream.write(json.dumps(record) + "\n")
PY
}

run_sink_assertion() {
  local file=$1 script=$2
  E2E_NO_DIAGNOSTICS=1 E2E_TMP="$TMP/parser" E2E_TMP_OWNED=0 \
    FLUENTBIT_NAMESPACE=drycc-fluentbit \
    bash -c "source '$LIB'; sink_requests() { cat '$file'; }; $script" 2>&1
}

run_sink_attempt_assertion() {
  local file=$1 script=$2
  E2E_NO_DIAGNOSTICS=1 E2E_TMP="$TMP/parser" E2E_TMP_OWNED=0 \
    FLUENTBIT_NAMESPACE=drycc-fluentbit \
    bash -c "source '$LIB'; sink_attempts() { cat '$file'; }; $script" 2>&1
}

test_sink_parser_accepts() {
  local file="$TMP/good.jsonl" out rc
  write_sink_fixture "$file" "2026-12-07T08:00:00Z" probe-1 e2e-logs
  out=$(run_sink_assertion "$file" \
    "sink_has_record logs-e2e-logs probe-1 && assert_ship_contract logs-e2e-logs e2e-logs probe-1")
  rc=$?
  if [ "$rc" -eq 0 ]; then
    pass "sink_parser_accepts"
  else
    fail_test "sink_parser_accepts (rc=$rc out='$out')"
  fi
}

test_sink_parser_rejects_wrong_pod() {
  local file="$TMP/wrong-pod.jsonl" out rc
  write_sink_fixture "$file" "2026-12-07T08:00:00Z" probe-1 e2e-logs
  out=$(run_sink_assertion "$file" \
    "assert_ship_contract logs-e2e-logs e2e-logs probe-2")
  rc=$?
  if [ "$rc" -ne 0 ]; then
    pass "sink_parser_rejects_wrong_pod"
  else
    fail_test "sink_parser_rejects_wrong_pod (out='$out')"
  fi
}

test_sink_contract_boot_line() {
  local file="$TMP/boot-line.jsonl" out rc
  python3 - "$file" <<'PY'
import json
import sys

lines = [
    {
        "kubernetes": {"namespace_name": "e2e-logs", "pod_name": "probe-1"},
        "timestamp": "2026-12-07T08:00:00Z",
        "log": "",
    },
    {
        "kubernetes": {"namespace_name": "e2e-logs", "pod_name": "probe-1"},
        "timestamp": "2026-12-07T08:00:01Z",
        "msg": "fluentbit-e2e-probe",
    },
]
record = {
    "path": "/api/v1/logs-e2e-logs/ingest",
    "body": "\n".join(json.dumps(line) for line in lines) + "\n",
}
with open(sys.argv[1], "w", encoding="utf-8") as stream:
    stream.write(json.dumps(record) + "\n")
PY
  out=$(run_sink_assertion "$file" \
    "assert_ship_contract logs-e2e-logs e2e-logs probe-1")
  rc=$?
  if [ "$rc" -eq 0 ]; then
    pass "sink_contract_boot_line"
  else
    fail_test "sink_contract_boot_line (rc=$rc out='$out')"
  fi
}

test_sink_parser_pipefail() {
  local file="$TMP/pipefail.jsonl" out rc
  write_sink_fixture "$file" "2026-12-07T08:00:00Z" probe-1 e2e-logs
  python3 - "$file" <<'PY'
import json
import sys

with open(sys.argv[1], "a", encoding="utf-8") as stream:
    for _ in range(2000):
        stream.write(json.dumps({
            "path": "/api/v1/other/ingest",
            "body": "{}\n",
        }) + "\n")
PY
  out=$(E2E_NO_DIAGNOSTICS=1 E2E_TMP="$TMP/parser-pipefail" E2E_TMP_OWNED=0 \
    FLUENTBIT_NAMESPACE=drycc-fluentbit \
    bash -c "set -o pipefail; source '$LIB'; sink_requests() { cat '$file'; }; sink_has_record logs-e2e-logs probe-1 && sink_body_for logs-e2e-logs probe-1 > /dev/null" 2>&1)
  rc=$?
  if [ "$rc" -eq 0 ]; then
    pass "sink_parser_pipefail"
  else
    fail_test "sink_parser_pipefail (rc=$rc out='$out')"
  fi
}

test_sink_parser_rejects_bad_timestamp() {
  local file="$TMP/bad-time.jsonl" out rc
  write_sink_fixture "$file" "not-a-time" probe-1 e2e-logs
  out=$(run_sink_assertion "$file" \
    "assert_ship_contract logs-e2e-logs e2e-logs probe-1")
  rc=$?
  if [ "$rc" -ne 0 ] && printf '%s' "$out" | grep -Fq 'not RFC3339'; then
    pass "sink_parser_rejects_bad_timestamp"
  else
    fail_test "sink_parser_rejects_bad_timestamp (rc=$rc out='$out')"
  fi
}

test_log_producer_manifest() {
  local file="$SCRIPT_DIR/log-producer.yaml" ok=1
  grep -Fq 'name: fluentbit-e2e-log' "$file" || ok=0
  grep -Fq 'imagePullPolicy: IfNotPresent' "$file" || ok=0
  grep -Fq 'fluentbit-e2e-probe' "$file" || ok=0
  grep -Fq 'seq' "$file" || ok=0
  grep -Fq '__PYTHON_DEV_IMAGE__' "$file" || ok=0
  if [ "$ok" = "1" ]; then
    pass "log_producer_manifest"
  else
    fail_test "log_producer_manifest"
  fi
}

test_ship_static_wiring() {
  local ok=1
  grep -Fq 'scenario_ship()' "$HARNESS" || ok=0
  grep -Fq 'apply_log_producer e2e-logs' "$HARNESS" || ok=0
  # These are literal source patterns, not shell expansions.
  # shellcheck disable=SC2016
  grep -Fq 'assert_ship_contract "$index" e2e-logs "$pod"' "$HARNESS" || ok=0
  # shellcheck disable=SC2016
  grep -Fq 'fallback="logs-${FLUENTBIT_NAMESPACE}"' "$HARNESS" || ok=0
  if [ "$ok" = "1" ]; then
    pass "ship_static_wiring"
  else
    fail_test "ship_static_wiring"
  fi
}

test_routing_static_wiring() {
  local ok=1
  grep -Fq 'scenario_routing()' "$HARNESS" || ok=0
  grep -Fq 'apply_log_producer e2e-logs-two' "$HARNESS" || ok=0
  grep -Fq 'logs-e2e-logs-two' "$HARNESS" || ok=0
  grep -Fq 'leaked into' "$HARNESS" || ok=0
  if [ "$ok" = "1" ]; then
    pass "routing_static_wiring"
  else
    fail_test "routing_static_wiring"
  fi
}

test_upgrade_chart_command() {
  local log="$TMP/upgrade.log" dir="$TMP/upgrade" ok=1
  mkdir -p "$dir"
  : > "$log"
  # shellcheck disable=SC2030,SC2031
  (
    export PATH="$FAKE_BIN:/usr/bin:/bin" FAKE_LOG="$log"
    export E2E_TMP="$dir" E2E_TMP_OWNED=0 E2E_NO_DIAGNOSTICS=1
    export VERSION=test-version FLUENTBIT_NAMESPACE=drycc-fluentbit
    export DEV_REGISTRY=registry.example.test CODENAME=test-codename
    # shellcheck source=/dev/null
    source "$LIB"
    upgrade_chart --set quickwit.logIndexPrefix=app-
  )
  grep -Fq 'helm upgrade fluentbit' "$log" || ok=0
  grep -Fq -- '--set imageTag=test-version' "$log" || ok=0
  grep -Fq -- '--set imageRegistry=registry.example.test' "$log" || ok=0
  grep -Fq -- '--set imagePullPolicy=IfNotPresent' "$log" || ok=0
  grep -Fq -- '--set quickwit.logIndexPrefix=app-' "$log" || ok=0
  if grep -Fq -- '--install' "$log"; then
    ok=0
  fi
  if [ "$ok" = "1" ]; then
    pass "upgrade_chart_command"
  else
    fail_test "upgrade_chart_command ($(tr '\n' '|' < "$log"))"
  fi
}

test_upgrade_chart_live_tag() {
  local log="$TMP/upgrade-live.log" dir="$TMP/upgrade-live" ok=1
  mkdir -p "$dir"
  : > "$log"
  # shellcheck disable=SC2030,SC2031
  (
    export PATH="$FAKE_BIN:/usr/bin:/bin" FAKE_LOG="$log"
    export E2E_TMP="$dir" E2E_TMP_OWNED=0 E2E_NO_DIAGNOSTICS=1
    export FLUENTBIT_NAMESPACE=drycc-fluentbit
    export DEV_REGISTRY=registry.example.test CODENAME=test-codename
    unset VERSION
    # shellcheck source=/dev/null
    source "$LIB"
    upgrade_chart
  )
  grep -Fq -- '--set imageTag=live-tag' "$log" || ok=0
  if [ "$ok" = "1" ]; then
    pass "upgrade_chart_live_tag"
  else
    fail_test "upgrade_chart_live_tag ($(tr '\n' '|' < "$log"))"
  fi
}

test_max_probe_seq() {
  local file="$TMP/seq.jsonl" out
  python3 - "$file" <<'PY'
import json
import sys

lines = []
for seq in (5, 9):
    lines.append(json.dumps({
        "kubernetes": {"namespace_name": "e2e-logs", "pod_name": "probe-1"},
        "timestamp": "2026-12-07T08:00:00Z",
        "message": json.dumps({"msg": "fluentbit-e2e-probe", "seq": seq}),
    }))
record = {
    "path": "/api/v1/logs-e2e-logs/ingest",
    "body": "\n".join(lines) + "\n",
}
with open(sys.argv[1], "w", encoding="utf-8") as stream:
    stream.write(json.dumps(record) + "\n")
PY
  out=$(run_sink_assertion "$file" "max_probe_seq logs-e2e-logs probe-1")
  if [ "$out" = "9" ]; then
    pass "max_probe_seq"
  else
    fail_test "max_probe_seq (got '$out')"
  fi
}

test_max_probe_seq_many_bodies() {
  local file="$TMP/seq-bodies.jsonl" out
  python3 - "$file" <<'PY'
import json
import sys

records = []
for seq in (5, 9):
    body = json.dumps({
        "kubernetes": {"namespace_name": "e2e-logs", "pod_name": "probe-1"},
        "timestamp": "2026-12-07T08:00:00Z",
        "msg": "fluentbit-e2e-probe",
        "seq": seq,
    }) + "\n"
    records.append({"path": "/api/v1/logs-e2e-logs/ingest", "body": body})
with open(sys.argv[1], "w", encoding="utf-8") as stream:
    for record in records:
        stream.write(json.dumps(record) + "\n")
PY
  out=$(run_sink_assertion "$file" "max_probe_seq logs-e2e-logs probe-1")
  if [ "$out" = "9" ]; then
    pass "max_probe_seq_many_bodies"
  else
    fail_test "max_probe_seq_many_bodies (got '$out')"
  fi
}

test_sink_probe_seq_exact() {
  local file="$TMP/probe-seq-exact.jsonl" out rc ok=1
  python3 - "$file" <<'PY'
import json
import sys

records = [
    ("/api/v1/logs-e2e-logs-retry/ingest", "probe-retry", 10),
    ("/api/v1/logs-e2e-logs-retry/ingest", "other-pod", 1),
    ("/api/v1/other/ingest", "probe-retry", 1),
]
with open(sys.argv[1], "w", encoding="utf-8") as stream:
    for path, pod, seq in records:
        body = json.dumps({
            "kubernetes": {"namespace_name": "e2e-logs-retry", "pod_name": pod},
            "msg": "fluentbit-e2e-probe",
            "seq": seq,
        }) + "\n"
        stream.write(json.dumps({"path": path, "body": body}) + "\n")
PY
  out=$(run_sink_assertion "$file" \
    "sink_has_probe_seq logs-e2e-logs-retry probe-retry 1" 2>&1)
  rc=$?
  if [ "$rc" -eq 0 ]; then
    ok=0
  fi
  python3 - "$file" <<'PY'
import json
import sys

body = json.dumps({
    "kubernetes": {"namespace_name": "e2e-logs-retry", "pod_name": "probe-retry"},
    "msg": "fluentbit-e2e-probe",
    "seq": 1,
}) + "\n"
with open(sys.argv[1], "a", encoding="utf-8") as stream:
    stream.write(json.dumps({
        "path": "/api/v1/logs-e2e-logs-retry/ingest",
        "body": body,
    }) + "\n")
PY
  out=$(run_sink_assertion "$file" \
    "sink_has_probe_seq logs-e2e-logs-retry probe-retry 1" 2>&1)
  rc=$?
  if [ "$rc" -ne 0 ]; then
    ok=0
  fi
  if [ "$ok" = "1" ]; then
    pass "sink_probe_seq_exact"
  else
    fail_test "sink_probe_seq_exact (rc=$rc out='$out')"
  fi
}

write_recovery_fixture() {
  local file=$1 scenario=$2
  python3 - "$file" "$scenario" <<'PY'
import json
import sys

path, scenario = sys.argv[1:3]
target = "/api/v1/logs-e2e-logs-retry/ingest"
fixtures = {
    "recovered": [
        ("/api/v1/other/ingest", "probe-retry", 1, 500),
        (target, "other-pod", 1, 500),
        (target, "probe-retry", 10, 200),
        (target, "probe-retry", 1, 500),
        (target, "probe-retry", 1, 500),
        ("/api/v1/other/ingest", "probe-retry", 1, 200),
        (target, "probe-retry", 1, 200),
    ],
    "success_then_failure": [
        (target, "probe-retry", 1, 200),
        (target, "probe-retry", 1, 500),
        (target, "probe-retry", 1, 200),
    ],
    "missing_failure": [(target, "probe-retry", 1, 200)],
    "missing_recovery": [
        (target, "probe-retry", 1, 500),
        (target, "probe-retry", 1, 500),
    ],
    "wrong_only": [
        (target, "other-pod", 1, 500),
        (target, "other-pod", 1, 200),
        ("/api/v1/other/ingest", "probe-retry", 1, 500),
        ("/api/v1/other/ingest", "probe-retry", 1, 200),
        (target, "probe-retry", 10, 500),
        (target, "probe-retry", 10, 200),
    ],
}
with open(path, "w", encoding="utf-8") as stream:
    for request_path, pod, seq, status in fixtures[scenario]:
        body = json.dumps({
            "kubernetes": {"namespace_name": "e2e-logs-retry", "pod_name": pod},
            "msg": "fluentbit-e2e-probe",
            "seq": seq,
        }) + "\n"
        stream.write(json.dumps({
            "path": request_path,
            "status": status,
            "body": body,
        }) + "\n")
PY
}

test_sink_probe_recovery_ordering() {
  local file="$TMP/recovery-ordering.jsonl" out rc ok=1
  write_recovery_fixture "$file" recovered
  out=$(run_sink_attempt_assertion "$file" \
    "sink_probe_seq_recovered logs-e2e-logs-retry probe-retry 1" 2>&1)
  rc=$?
  [ "$rc" -eq 0 ] || ok=0

  for scenario in success_then_failure missing_failure missing_recovery; do
    write_recovery_fixture "$file" "$scenario"
    out=$(run_sink_attempt_assertion "$file" \
      "sink_probe_seq_recovered logs-e2e-logs-retry probe-retry 1" 2>&1)
    rc=$?
    [ "$rc" -ne 0 ] || ok=0
  done
  if [ "$ok" = "1" ]; then
    pass "sink_probe_recovery_ordering"
  else
    fail_test "sink_probe_recovery_ordering (rc=$rc out='$out')"
  fi
}

test_sink_probe_recovery_exact_matching() {
  local file="$TMP/recovery-exact.jsonl" out rc ok=1
  write_recovery_fixture "$file" recovered
  out=$(run_sink_attempt_assertion "$file" \
    "sink_probe_seq_recovered logs-e2e-logs-retry probe-retry 1" 2>&1)
  rc=$?
  [ "$rc" -eq 0 ] || ok=0

  write_recovery_fixture "$file" wrong_only
  out=$(run_sink_attempt_assertion "$file" \
    "sink_probe_seq_recovered logs-e2e-logs-retry probe-retry 1" 2>&1)
  rc=$?
  [ "$rc" -ne 0 ] || ok=0
  if [ "$ok" = "1" ]; then
    pass "sink_probe_recovery_exact_matching"
  else
    fail_test "sink_probe_recovery_exact_matching (rc=$rc out='$out')"
  fi
}

test_prefix_static_wiring() {
  local ok=1
  grep -Fq 'quickwit.logIndexPrefix=app-' "$HARNESS" || ok=0
  grep -Fq 'app-e2e-logs-prefix' "$HARNESS" || ok=0
  grep -Fq 'logs-e2e-logs-rollback' "$HARNESS" || ok=0
  if [ "$ok" = "1" ]; then
    pass "prefix_static_wiring"
  else
    fail_test "prefix_static_wiring"
  fi
}

test_restart_static_wiring() {
  local ok=1
  grep -Fq 'delete pod -l app=drycc-fluentbit' "$HARNESS" || ok=0
  grep -Fq 'sink_seq_above' "$HARNESS" || ok=0
  grep -Fq 'fluentbit_pod_changed' "$HARNESS" || ok=0
  if [ "$ok" = "1" ]; then
    pass "restart_static_wiring"
  else
    fail_test "restart_static_wiring"
  fi
}

test_retry_static_wiring() {
  local body ok=1 producer_count index_line install_line
  body=$(sed -n '/^scenario_retry() {/,/^}/p' "$HARNESS")
  [ -n "$body" ] || ok=0
  grep -Fq 'ensure_base_install' <<< "$body" || ok=0
  grep -Fq 'local index=logs-e2e-logs-retry' <<< "$body" || ok=0
  # Literal source patterns, not shell expansions.
  # shellcheck disable=SC2016
  grep -Fq 'install_sink 2 "/api/v1/$index/ingest"' <<< "$body" || ok=0
  index_line=$(grep -n 'local index=logs-e2e-logs-retry' <<< "$body" | cut -d: -f1)
  install_line=$(grep -n 'install_sink 2 ' <<< "$body" | cut -d: -f1)
  [ -n "$index_line" ] && [ -n "$install_line" ] && [ "$index_line" -lt "$install_line" ] || ok=0
  producer_count=$(grep -c 'apply_log_producer ' <<< "$body")
  [ "$producer_count" -eq 1 ] || ok=0
  # shellcheck disable=SC2016
  grep -Fq 'sink_probe_seq_recovered "$index" "$pod" 1' <<< "$body" || ok=0
  # shellcheck disable=SC2016
  grep -Fq 'sink_has_probe_seq "$index" "$pod" 1' <<< "$body" || ok=0
  # shellcheck disable=SC2016
  grep -Fq 'assert_ship_contract "$index" e2e-logs-retry "$pod"' <<< "$body" || ok=0
  grep -Fq '.status.containerStatuses[?(@.name=="drycc-fluentbit")].restartCount' <<< "$body" || ok=0
  grep -Fq 'delete_log_producer e2e-logs-retry' <<< "$body" || ok=0
  if [ "$ok" = "1" ]; then
    pass "retry_static_wiring"
  else
    fail_test "retry_static_wiring"
  fi
}

test_diagnostics_include_previous_logs() {
  local log="$TMP/diagnostics.log" dir="$TMP/diagnostics-test" ok=1
  mkdir -p "$dir"
  : > "$log"
  : > "$dir/kubeconfig"
  # shellcheck disable=SC2030,SC2031
  (
    export PATH="$FAKE_BIN:/usr/bin:/bin" FAKE_LOG="$log"
    export E2E_TMP="$dir" E2E_TMP_OWNED=0 E2E_NO_DIAGNOSTICS=0
    export CLUSTER=test-cluster KUBECONFIG="$dir/kubeconfig"
    export FLUENTBIT_NAMESPACE=drycc-fluentbit
    # shellcheck source=/dev/null
    source "$LIB"
    dump_diagnostics > /dev/null 2>&1
  )
  grep -Fq 'kubectl -n drycc-fluentbit logs -l app=drycc-fluentbit --all-containers --tail=100' "$log" || ok=0
  grep -Fq 'kubectl -n drycc-fluentbit logs -l app=drycc-fluentbit --previous --tail=100' "$log" || ok=0
  if [ "$ok" = "1" ]; then
    pass "diagnostics_include_previous_logs"
  else
    fail_test "diagnostics_include_previous_logs ($(tr '\n' '|' < "$log"))"
  fi
}

test_require_e2e_env() {
  local out rc
  out=$(env -u DEV_REGISTRY -u CODENAME PATH="$FAKE_BIN:/usr/bin:/bin" \
    E2E_TMP="$TMP/require-env" E2E_TMP_OWNED=0 E2E_NO_DIAGNOSTICS=1 \
    bash -c "source '$LIB'; require_e2e_env" 2>&1)
  rc=$?
  if [ "$rc" -ne 0 ] && printf '%s' "$out" | grep -Fq 'DEV_REGISTRY must be set'; then
    pass "require_e2e_env_missing_registry"
  else
    fail_test "require_e2e_env_missing_registry (rc=$rc out='$out')"
  fi

  out=$(env -u CODENAME DEV_REGISTRY=registry.example.test \
    PATH="$FAKE_BIN:/usr/bin:/bin" E2E_TMP="$TMP/require-env2" \
    E2E_TMP_OWNED=0 E2E_NO_DIAGNOSTICS=1 \
    bash -c "source '$LIB'; require_e2e_env" 2>&1)
  rc=$?
  if [ "$rc" -ne 0 ] && printf '%s' "$out" | grep -Fq 'CODENAME must be set'; then
    pass "require_e2e_env_missing_codename"
  else
    fail_test "require_e2e_env_missing_codename (rc=$rc out='$out')"
  fi

  out=$(DEV_REGISTRY=registry.example.test CODENAME=test-codename \
    PATH="$FAKE_BIN:/usr/bin:/bin" E2E_TMP="$TMP/require-env3" \
    E2E_TMP_OWNED=0 E2E_NO_DIAGNOSTICS=1 \
    bash -c "source '$LIB'; require_e2e_env; printf '%s\n%s\n%s\n' \"\$PYTHON_DEV_IMAGE\" \"\$FLUENTBIT_IMAGE_PREFIX\" \"\$DRYCC_REGISTRY\"" 2>&1)
  rc=$?
  if [ "$rc" -eq 0 ] \
    && printf '%s' "$out" | grep -Fxq 'registry.example.test/drycc/python-dev:latest' \
    && printf '%s' "$out" | grep -Fxq 'registry.example.test/drycc/fluentbit' \
    && printf '%s' "$out" | grep -Fxq 'registry.example.test'; then
    pass "require_e2e_env_derives_images"
  else
    fail_test "require_e2e_env_derives_images (rc=$rc out='$out')"
  fi
}

test_sink_uses_dev_registry() {
  local log="$TMP/sink.log" stdin_log="$TMP/sink-stdin.yaml" dir="$TMP/sink" ok=1
  mkdir -p "$dir"
  : > "$log"
  : > "$stdin_log"
  # shellcheck disable=SC2030,SC2031
  (
    export PATH="$FAKE_BIN:/usr/bin:/bin"
    export FAKE_LOG="$log" FAKE_STDIN_LOG="$stdin_log"
    export E2E_TMP="$dir" E2E_TMP_OWNED=0 E2E_NO_DIAGNOSTICS=1
    export DEV_REGISTRY=registry.example.test CODENAME=test-codename
    export FLUENTBIT_NAMESPACE=drycc-fluentbit
    # shellcheck source=/dev/null
    source "$LIB"
    install_sink
  )
  grep -Fq 'registry.example.test/drycc/python-dev:latest' "$stdin_log" || ok=0
  grep -Fq 'value: "0"' "$stdin_log" || ok=0
  grep -Fq 'value: ""' "$stdin_log" || ok=0
  if grep -Fq 'registry.drycc.dev' "$stdin_log"; then
    ok=0
  fi
  grep -Fq 'apply -n drycc-fluentbit -f -' "$log" || ok=0
  if [ "$ok" = "1" ]; then
    pass "sink_uses_dev_registry"
  else
    fail_test "sink_uses_dev_registry (stdin=$(tr '\n' '|' < "$stdin_log"))"
  fi
}

test_sink_fail_first_substitution() {
  local log="$TMP/sink-retry.log" stdin_log="$TMP/sink-retry-stdin.yaml" dir="$TMP/sink-retry" ok=1
  mkdir -p "$dir"
  : > "$log"
  : > "$stdin_log"
  # shellcheck disable=SC2030,SC2031
  (
    export PATH="$FAKE_BIN:/usr/bin:/bin"
    export FAKE_LOG="$log" FAKE_STDIN_LOG="$stdin_log"
    export E2E_TMP="$dir" E2E_TMP_OWNED=0 E2E_NO_DIAGNOSTICS=1
    export DEV_REGISTRY=registry.example.test CODENAME=test-codename
    export FLUENTBIT_NAMESPACE=drycc-fluentbit
    # shellcheck source=/dev/null
    source "$LIB"
    install_sink 2 /api/v1/logs-e2e-logs-retry/ingest
  )
  grep -Fq 'value: "2"' "$stdin_log" || ok=0
  grep -Fq 'value: "/api/v1/logs-e2e-logs-retry/ingest"' "$stdin_log" || ok=0
  grep -Fq 'rollout status deployment/drycc-quickwit-indexer' "$log" || ok=0
  if [ "$ok" = "1" ]; then
    pass "sink_fail_first_substitution"
  else
    fail_test "sink_fail_first_substitution"
  fi
}

test_log_producer_uses_dev_registry() {
  local log="$TMP/producer.log" stdin_log="$TMP/producer-stdin.yaml" dir="$TMP/producer" ok=1
  mkdir -p "$dir"
  : > "$log"
  : > "$stdin_log"
  # shellcheck disable=SC2030,SC2031
  (
    export PATH="$FAKE_BIN:/usr/bin:/bin"
    export FAKE_LOG="$log" FAKE_STDIN_LOG="$stdin_log"
    export E2E_TMP="$dir" E2E_TMP_OWNED=0 E2E_NO_DIAGNOSTICS=1
    export DEV_REGISTRY=registry.example.test CODENAME=test-codename
    # shellcheck source=/dev/null
    source "$LIB"
    apply_log_producer e2e-logs
  )
  grep -Fq 'registry.example.test/drycc/python-dev:latest' "$stdin_log" || ok=0
  if grep -Fq 'registry.drycc.dev' "$stdin_log"; then
    ok=0
  fi
  grep -Fq 'apply -n e2e-logs -f -' "$log" || ok=0
  if [ "$ok" = "1" ]; then
    pass "log_producer_uses_dev_registry"
  else
    fail_test "log_producer_uses_dev_registry (stdin=$(tr '\n' '|' < "$stdin_log"))"
  fi
}

test_build_uses_dev_registry() {
  local dockerfile="$SCRIPT_DIR/../Dockerfile" makefile="$SCRIPT_DIR/../Makefile" ok=1
  grep -Fq 'ARG DEV_REGISTRY' "$dockerfile" || ok=0
  # Literal source patterns, not shell expansions.
  # shellcheck disable=SC2016
  grep -Fq 'FROM ${DEV_REGISTRY}/drycc/go-dev' "$dockerfile" || ok=0
  # shellcheck disable=SC2016
  grep -Fq 'FROM ${DEV_REGISTRY}/drycc/base:${CODENAME}' "$dockerfile" || ok=0
  if grep -Fq 'FROM registry.drycc.dev' "$dockerfile"; then
    ok=0
  fi
  # shellcheck disable=SC2016
  grep -Fq -- '--build-arg DEV_REGISTRY=${DEV_REGISTRY}' "$makefile" || ok=0
  if [ "$ok" = "1" ]; then
    pass "build_uses_dev_registry"
  else
    fail_test "build_uses_dev_registry"
  fi
}

test_ci_passes_injected_env() {
  local file="$SCRIPT_DIR/../.woodpecker/e2e-linux.yml" ok=1
  [ "$(grep -c 'from_secret: dev_registry' "$file")" -ge 2 ] || ok=0
  [ "$(grep -c 'from_secret: codename' "$file")" -ge 2 ] || ok=0
  if [ "$ok" = "1" ]; then
    pass "ci_passes_injected_env"
  else
    fail_test "ci_passes_injected_env"
  fi
}

main() {
  if [ ! -f "$LIB" ]; then
    fail_test "e2e_lib.sh exists"
  fi
  if [ ! -f "$HARNESS" ]; then
    fail_test "fluentbit-e2e.sh exists"
  fi
  test_cluster_name_reuse
  test_cluster_name_unique
  test_missing_tool_fails
  test_helm_v3_accepted
  test_helm_v4_accepted
  test_helm_v2_rejected
  test_cleanup_preserves_inherited_kubeconfig
  test_cleanup_never_blanket_deletes
  test_list_core
  test_list_extended
  test_unknown_only_exit_2
  test_sink_manifest
  test_sink_fault_injection
  test_values_manifest
  test_install_chart_command
  test_base_install_sink_explicit_zero
  test_install_chart_requires_version
  test_build_and_load_command
  test_preloaded_images_failure
  test_log_producer_manifest
  test_sink_parser_accepts
  test_sink_contract_boot_line
  test_sink_parser_pipefail
  test_sink_parser_rejects_wrong_pod
  test_sink_parser_rejects_bad_timestamp
  test_ship_static_wiring
  test_routing_static_wiring
  test_upgrade_chart_command
  test_upgrade_chart_live_tag
  test_max_probe_seq
  test_max_probe_seq_many_bodies
  test_sink_probe_seq_exact
  test_sink_probe_recovery_ordering
  test_sink_probe_recovery_exact_matching
  test_prefix_static_wiring
  test_restart_static_wiring
  test_retry_static_wiring
  test_diagnostics_include_previous_logs
  test_require_e2e_env
  test_sink_uses_dev_registry
  test_sink_fail_first_substitution
  test_log_producer_uses_dev_registry
  test_build_uses_dev_registry
  test_ci_passes_injected_env
  printf '\n%s passed, %s failed\n' "$PASSES" "$FAILURES"
  [ "$FAILURES" -eq 0 ]
}

main "$@"