#!/usr/bin/env bash
# Delete everything the sample created, and only that.
#
#   ./scripts/cleanup.sh
#
# ORDER MATTERS:
#   1. the controller   -- so it does not race the deletes below.
#   2. sandbox pods     -- each holds a volume claim.
#   3. volume claims    -- deleting a claim deletes its EBS volume (reclaim policy Delete).
#   4. the namespace    -- with its RBAC.
#   5. the StorageClass -- only when it carries the sample's label.
#
# Nothing inside the namespace is touched unless the namespace carries the sample's label.
# A lookup that fails means "could not determine": the script says so and exits non-zero.
# It never removes anything shared: the EBS CSI driver and the sandbox RuntimeClass stay.
# shellcheck source=common.sh
. "$(dirname "${BASH_SOURCE[0]}")/common.sh"

incomplete=0
state="$(namespace_state)" || exit 1
case "$state" in
  absent)  echo "namespace $NAMESPACE is absent; nothing to delete there" ;;
  foreign) die "namespace $NAMESPACE does not carry app.kubernetes.io/managed-by=$SAMPLE; not deleting anything in it" ;;
  ours)
    kc delete deployment sandbox-reaper --ignore-not-found --wait=true
    kc delete pods --all --wait=true --timeout=180s
    kc delete persistentvolumeclaims --all --wait=true --timeout=300s || incomplete=1
    left="$(kc get persistentvolumeclaims -o name 2>&1)" || { echo "could not list claims: $left" >&2; incomplete=1; }
    [[ -z "$left" ]] || { echo "claims still present: $left" >&2; incomplete=1; }
    kc_cluster delete namespace "$NAMESPACE" --wait=true --timeout=300s || incomplete=1
    ;;
esac

# The class: delete only when it is ours.
if mark="$(kc_cluster get storageclass "$STORAGE_CLASS" -o jsonpath='{.metadata.labels.app\.kubernetes\.io/managed-by}' 2>&1)"; then
  if [[ "$mark" == "$SAMPLE" ]]; then
    kc_cluster delete storageclass "$STORAGE_CLASS" || incomplete=1
  else
    echo "StorageClass $STORAGE_CLASS does not carry the sample's label; left in place" >&2
    incomplete=1
  fi
elif [[ "$mark" == *"(NotFound): storageclasses.storage.k8s.io \"$STORAGE_CLASS\" not found"* ]]; then
  echo "StorageClass $STORAGE_CLASS is absent"
else
  echo "could not read StorageClass $STORAGE_CLASS: $mark" >&2
  incomplete=1
fi

if [[ "$incomplete" -ne 0 ]]; then
  echo "clean up is incomplete; see the messages above" >&2
  exit 1
fi
echo "clean up done"
