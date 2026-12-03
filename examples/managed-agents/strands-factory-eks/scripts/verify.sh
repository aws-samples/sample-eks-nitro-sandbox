#!/usr/bin/env bash
# Run the sample's own checks against the cluster: unit tests, the permissions of the
# agent's cluster role, then the live sandbox checks.
#
#   ./scripts/verify.sh            # about 3 minutes
#   VERIFY_IMDS=1 ./scripts/verify.sh   # also probes the instance metadata address
#
# Needs Python 3.10 to 3.13 with: pip install 'strands-agents>=1.66' 'kubernetes>=37' pyyaml pytest
# shellcheck source=common.sh
. "$(dirname "${BASH_SOURCE[0]}")/common.sh"
cd "$SAMPLE_DIR"

python3 -W ignore -m pytest tests -q -p no:cacheprovider

echo "--- what the agent's cluster role may do (kubectl auth can-i, as the group)"
can() { # expected-answer, then the verb and resource
  want="$1"; shift
  got="$(kubectl --context "$KUBE_CONTEXT" auth can-i --as=agent --as-group=strands-factory-eks:sandbox-client "$@" 2>&1 || true)"
  printf '%-4s %s\n' "$got" "$*"
  [[ "$got" == "$want" ]] || { echo "expected $want" >&2; exit 1; }
}
can yes create pods -n "$NAMESPACE"
can yes create pods/exec -n "$NAMESPACE"
can yes get pods/exec -n "$NAMESPACE"
can yes delete persistentvolumeclaims -n "$NAMESPACE"
can no get secrets -n "$NAMESPACE"
can no create rolebindings -n "$NAMESPACE"
can no create pods -n default
can no create pods/exec -n kube-system

echo "--- live sandbox checks"
KUBE_CONTEXT="$KUBE_CONTEXT" NAMESPACE="$NAMESPACE" STORAGE_CLASS="$STORAGE_CLASS" python3 -W ignore scripts/live_check.py sandbox
