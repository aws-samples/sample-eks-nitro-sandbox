#!/usr/bin/env bash
# Remove what setup.sh created: the namespace and the pods in it. The blueprint creates no
# AWS resources. Deletes the namespace only when it carries this blueprint's mark, and exits
# non-zero when it could not check or did not remove it.
#
#   KUBE_CONTEXT=<your context> ./scripts/clean.sh
set -euo pipefail

NAMESPACE="${NAMESPACE:-pcr17-sample}"
MARK="pcr17-from-annotation"
KUBE_CONTEXT="${KUBE_CONTEXT:-}"

die() { echo "ERROR: $*" >&2; exit 1; }
[[ -n "$KUBE_CONTEXT" ]] || die "set KUBE_CONTEXT to your cluster's context; this script never uses the current context"
kc() { kubectl --context "$KUBE_CONTEXT" "$@"; }

ns_out="$(kc get namespace "$NAMESPACE" --ignore-not-found \
  -o jsonpath='{.metadata.name}{"|"}{.metadata.labels.app\.kubernetes\.io/managed-by}')" \
  || die "could not determine whether namespace $NAMESPACE exists; removed nothing"
if [[ -z "$ns_out" ]]; then
  echo "namespace $NAMESPACE is not there; nothing to remove"
  exit 0
fi
[[ "${ns_out#*|}" == "$MARK" ]] \
  || die "namespace $NAMESPACE is not this blueprint's (managed-by='${ns_out#*|}'); removed nothing"

kc delete namespace "$NAMESPACE" --wait=true --timeout=10m
left="$(kc get namespace "$NAMESPACE" --ignore-not-found -o name)" || die "could not confirm that $NAMESPACE is gone"
[[ -z "$left" ]] || die "namespace $NAMESPACE is still there"
echo "removed namespace $NAMESPACE"
