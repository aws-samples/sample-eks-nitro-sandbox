#!/usr/bin/env bash
# Set up the namespace, storage class, RBAC and idle-and-delete controller.
#
#   ./scripts/setup.sh
#
# Safe to run again. It creates the namespace only when it is absent, reuses a namespace that
# carries the sample's label, and stops on one that does not. It never changes a cluster-wide
# setting and never applies a manifest over an existing StorageClass.
# shellcheck source=common.sh
. "$(dirname "${BASH_SOURCE[0]}")/common.sh"

if rc="$(kc_cluster get runtimeclass isolated-sandbox -o name 2>&1)"; then :
elif [[ "$rc" == *'(NotFound): runtimeclasses.node.k8s.io "isolated-sandbox" not found'* ]]; then
  die "RuntimeClass isolated-sandbox is not on this cluster. Nitro Sandboxes need an EKS cluster on Kubernetes 1.36 or later; see the prerequisites."
else
  die "could not read RuntimeClass isolated-sandbox: $rc"
fi

# ---- namespace ----
state="$(namespace_state)" || exit 1
case "$state" in
  absent)  render "$SAMPLE_DIR/deploy/namespace.yaml" | kc_cluster create -f - ;;
  ours)    echo "reusing namespace $NAMESPACE"; kc_cluster label namespace "$NAMESPACE" pod-security.kubernetes.io/enforce=baseline --overwrite ;;
  foreign) die "namespace $NAMESPACE exists and does not carry app.kubernetes.io/managed-by=$SAMPLE; it belongs to something else. Set NAMESPACE in .env to a free name." ;;
esac

# ---- storage class: choose, never change ----
if prov="$(kc_cluster get storageclass "$STORAGE_CLASS" -o jsonpath='{.provisioner}' 2>&1)"; then
  [[ "$prov" == "ebs.csi.eks.amazonaws.com" ]] \
    || die "StorageClass $STORAGE_CLASS exists with provisioner '$prov', not ebs.csi.eks.amazonaws.com. Set STORAGE_CLASS in .env to another name."
  echo "reusing StorageClass $STORAGE_CLASS"
elif [[ "$prov" == *"(NotFound): storageclasses.storage.k8s.io \"$STORAGE_CLASS\" not found"* ]]; then
  render "$SAMPLE_DIR/deploy/storageclass.yaml" | kc_cluster create -f -
else
  die "could not read StorageClass $STORAGE_CLASS: $prov"
fi

# ---- RBAC ----
render "$SAMPLE_DIR/deploy/rbac.yaml" | kc apply -f -

# ---- controller ----
kc create configmap reaper-src --from-file=reaper.py="$SAMPLE_DIR/src/reaper.py" --dry-run=client -o yaml \
  | kc label --local -f - app.kubernetes.io/managed-by="$SAMPLE" -o yaml | kc apply -f -
render "$SAMPLE_DIR/deploy/reaper.yaml" | kc apply -f -
kc rollout restart deployment/sandbox-reaper >/dev/null
kc rollout status deployment/sandbox-reaper --timeout=300s

echo
echo "ready. The agent's cluster role needs the Kubernetes group strands-factory-eks:sandbox-client"
echo "on its EKS access entry (see the page). Namespace: $NAMESPACE, StorageClass: $STORAGE_CLASS."
