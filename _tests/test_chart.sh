#!/usr/bin/env bash
# Rendered-chart regression tests for the fluentbit chart.
#
# These tests require only Helm and Python 3; they do not contact a Kubernetes
# cluster. They pin the output contract the E2E suite depends on.
set -euo pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
REPO_ROOT=$(cd "$SCRIPT_DIR/.." && pwd)
CHART_DIR="$REPO_ROOT/charts/fluentbit"

for command_name in helm python3; do
  command -v "$command_name" > /dev/null 2>&1 \
    || { printf 'not ok - required command not found: %s\n' "$command_name" >&2; exit 1; }
done

rendered=$(mktemp)
diagnostic_rendered=$(mktemp)
trap 'rm -f "$rendered" "$diagnostic_rendered"' EXIT

helm dependency build "$CHART_DIR" > /dev/null
helm template e2e "$CHART_DIR" --namespace drycc-fluentbit \
  --set imageRegistry=registry.example.test > "$rendered"
helm template e2e "$CHART_DIR" --namespace drycc-fluentbit \
  --set imageRegistry=registry.example.test \
  --set diagnosticMode.enabled=true > "$diagnostic_rendered"

python3 - "$rendered" "$diagnostic_rendered" <<'PY'
from pathlib import Path
import re
import sys

text = Path(sys.argv[1]).read_text()
diagnostic_text = Path(sys.argv[2]).read_text()
failures = []


def check(name, pattern, rendered_text=text):
    if not re.search(pattern, rendered_text, re.MULTILINE):
        failures.append(name)


check("base_url", r"^\s*Base_URL\s+http://drycc-quickwit-indexer:7280\s*$")
check(
    "index_name_template",
    r'^\s*Index_Name\s+logs-\{\{ \.kubernetes\.namespace_name'
    r' \| default "drycc-fluentbit" \}\}\s*$',
)
check("plugin_path", r"^\s*Path\s+/opt/drycc/fluent-bit/lib/out_quickwit[.]so\s*$")
check("init_image", r"image:\s+registry[.]example[.]test/drycc/python-dev:latest")
check(
    "normal_shell_startup",
    r"^[ \t]*args:[ \t]*\n"
    r"[ \t]*- /bin/sh[ \t]*\n"
    r"[ \t]*- -c[ \t]*\n"
    r"[ \t]*- \|[ \t]*$",
)
check("normal_nofile_soft_to_hard", r'^[ \t]*ulimit -n "\$\(ulimit -Hn\)"[ \t]*$')
check(
    "normal_exec_fluentbit",
    r"^[ \t]*exec fluent-bit --config=/opt/drycc/fluent-bit/etc/fluent-bit/fluent-bit.conf[ \t]*$",
)
check(
    "diagnostic_override",
    r"^[ \t]*command:[ \t]*\n"
    r"[ \t]*- sleep[ \t]*\n"
    r"[ \t]*args:[ \t]*\n"
    r"[ \t]*- infinity[ \t]*$",
    diagnostic_text,
)
if "ulimit -n" in diagnostic_text or "exec fluent-bit" in diagnostic_text:
    failures.append("diagnostic_no_collector_startup")

documents = re.split(r"(?m)^---\s*$", text)
service_accounts = [
    document
    for document in documents
    if re.search(r"^kind:\s+ServiceAccount\s*$", document, re.MULTILINE)
    and re.search(r"^\s+name:\s+drycc-fluentbit\s*$", document, re.MULTILINE)
]
if not service_accounts:
    failures.append("service_account_drycc_fluentbit")

if re.search(r"^kind:\s+ClusterRole(Binding)?\s*$", text, re.MULTILINE):
    failures.append("no_cluster_rbac")

if failures:
    for name in failures:
        print(f"not ok - {name}", file=sys.stderr)
    sys.exit(1)
print("ok - rendered fluentbit chart")
PY