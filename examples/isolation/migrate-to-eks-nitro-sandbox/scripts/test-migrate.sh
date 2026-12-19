#!/usr/bin/env bash
# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
# Test the checks in migrate.sh by running the real script with stub `aws` and `kubectl`
# commands first on PATH. Each check is run on an input it must accept and on one it must
# reject. A stub fails only the call that its check makes, so the script reaches that check.
# No cluster and no AWS account are used.
#
# Usage: scripts/test-migrate.sh
set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
mkdir "$work/bin"

cat >"$work/bin/aws" <<'STUB'
#!/usr/bin/env bash
case "$*" in
  *"eks describe-cluster"*) echo "$STUB_API_ENDPOINT" ;;
  *"eks describe-nodegroup"*)
    if [ -n "${STUB_NODEGROUP_ERROR:-}" ]; then echo "$STUB_NODEGROUP_ERROR" >&2; exit 254; fi
    echo "$STUB_NODEGROUP_TAG" ;;
  *"eks wait"*)
    if [ "${STUB_WAIT_RC:-0}" -ne 0 ]; then echo "wait failed" >&2; fi
    exit "${STUB_WAIT_RC:-0}" ;;
esac
exit 0
STUB

cat >"$work/bin/kubectl" <<'STUB'
#!/usr/bin/env bash
echo "$*" >>"$STUB_LOG"
case "$*" in
  *"config view"*) echo "$STUB_CONTEXT_SERVER" ;;
  *"get namespace"*)
    if [ -n "${STUB_NAMESPACE_FAIL:-}" ]; then echo "forbidden" >&2; exit 1; fi
    printf '%s' "$STUB_NAMESPACE_MARK" ;;
  *"get deployment tool-runner"*) printf 'gvisor' ;;
  *"drain"*)
    if [ -n "${STUB_DRAIN_ERROR:-}" ]; then echo "$STUB_DRAIN_ERROR" >&2; exit 1; fi ;;
  *"get nodes"*)
    if [ -n "${STUB_NODES_FAIL:-}" ]; then echo "connection refused" >&2; exit 1; fi
    echo "node/stub-node" ;;
esac
exit 0
STUB
chmod +x "$work/bin/aws" "$work/bin/kubectl"

mark="migrate-to-eks-nitro-sandbox"
failures=0
cases=0

# check NAME EXPECTED_RC EXPECTED_TEXT [VAR=value]...
# Runs migrate.sh with the stubs and the given settings. The run must end with EXPECTED_RC and
# print EXPECTED_TEXT.
check() {
  local name="$1" want_rc="$2" want_text="$3"
  shift 3
  local out rc=0
  : >"$work/calls.log"
  out="$(env PATH="$work/bin:$PATH" STUB_LOG="$work/calls.log" \
    STUB_API_ENDPOINT="https://api.example" STUB_CONTEXT_SERVER="https://api.example" \
    STUB_NAMESPACE_MARK="$mark" STUB_NODEGROUP_TAG="$mark" \
    "$@" "$here/migrate.sh" --cluster test --region us-west-2 ${EXTRA_ARGS[@]+"${EXTRA_ARGS[@]}"} 2>&1)" || rc=$?
  cases=$((cases + 1))
  if [ "$rc" -eq "$want_rc" ] && grep -qF -- "$want_text" <<<"$out"; then
    echo "ok   $name (exit $rc)"
  else
    echo "FAIL $name: wanted exit $want_rc and '$want_text', got exit $rc"
    while IFS= read -r line; do echo "     | $line"; done <<<"$out"
    failures=$((failures + 1))
  fi
}

EXTRA_ARGS=(--dry-run --node-group kata-qemu)
check "context: matching endpoint is accepted" 0 "done"
check "context: other endpoint is rejected" 1 "not at cluster 'test'" \
  STUB_CONTEXT_SERVER="https://other.example"
check "namespace label: right label is accepted" 0 "done"
check "namespace label: wrong label is rejected" 1 "does not have the label ManagedBy=$mark" \
  STUB_NAMESPACE_MARK="somebody-else"
check "namespace label: failed read is rejected" 1 "could not read namespace" \
  STUB_NAMESPACE_FAIL=1
check "node group tag: right tag is accepted" 0 "DRY RUN, not run: aws eks delete-nodegroup"
check "node group tag: wrong tag is rejected" 1 "does not have the tag ManagedBy=$mark" \
  STUB_NODEGROUP_TAG="None"
check "node group tag: missing group is skipped" 0 "does not exist in cluster 'test'; skipped" \
  STUB_NODEGROUP_ERROR="An error occurred (ResourceNotFoundException) when calling DescribeNodegroup"
check "node group tag: other error is rejected" 1 "could not describe node group" \
  STUB_NODEGROUP_ERROR="An error occurred (AccessDeniedException) when calling DescribeNodegroup"

# A dry run must change nothing: no cordon, and every patch and drain carries --dry-run=server.
check "dry run: runs" 0 "done"
bad="$(grep -E '(^| )(patch|drain|cordon) ' "$work/calls.log" | grep -v -e '--dry-run=server' || true)"
cases=$((cases + 1))
if [ -z "$bad" ] && grep -q ' patch ' "$work/calls.log" && grep -q '^drain ' "$work/calls.log" \
  && ! grep -qE '(^| )cordon ' "$work/calls.log"; then
  echo "ok   dry run: patch and drain carry --dry-run=server, no cordon"
else
  echo "FAIL dry run: a mutating kubectl call ran for real, or the calls were not made"
  echo "$bad"
  failures=$((failures + 1))
fi
cases=$((cases + 1))
if grep -q -e '--force' "$work/calls.log"; then
  echo "FAIL drain: --force was used"
  failures=$((failures + 1))
else
  echo "ok   drain: --force is not used"
fi
check "drain: a pod with no controller names the cleanup command" 1 "disk_test.py cleanup" \
  STUB_DRAIN_ERROR="error: cannot delete Pods that declare no controller (use --force to override): tool-runner/disk-kata-qemu"
check "drain: other drain errors are rejected" 1 "drain failed for another reason" \
  STUB_DRAIN_ERROR="drain failed for another reason"
check "node list: failed read is rejected" 1 "could not list the nodes of group" STUB_NODES_FAIL=1

EXTRA_ARGS=(--node-group kata-qemu)
check "wait: finished wait is accepted" 0 "done"
cases=$((cases + 1))
if grep -q '^cordon ' "$work/calls.log" && grep -q 'rollout status' "$work/calls.log"; then
  echo "ok   real run: waits for the rollout, then cordons"
else
  echo "FAIL real run: rollout status or cordon is missing"
  failures=$((failures + 1))
fi
check "wait: failed wait is rejected" 255 "wait failed" STUB_WAIT_RC=255

echo "$((cases - failures)) of $cases cases passed"
[ "$failures" -eq 0 ]
