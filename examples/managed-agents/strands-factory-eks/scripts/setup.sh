#!/usr/bin/env bash
# Set up the namespace, storage class, RBAC, network policy and idle-and-delete controller.
#
#   ./scripts/setup.sh
#
# Safe to run again. It creates the namespace only when it is absent, reuses a namespace that
# carries the sample's label, and stops on one that does not. It never changes a cluster-wide
# setting and never applies a manifest over an existing StorageClass.
# shellcheck source=common.sh
. "$(dirname "${BASH_SOURCE[0]}")/common.sh"

kc_cluster get runtimeclass isolated-sandbox >/dev/null 2>&1 \
  || die "RuntimeClass isolated-sandbox is not on this cluster. Nitro Sandboxes need an EKS cluster on Kubernetes 1.36 or later; see the prerequisites."

# ---- namespace ----
state="$(namespace_state)" || exit 1
case "$state" in
  absent)  render "$SAMPLE_DIR/deploy/namespace.yaml" | kc_cluster create -f - ;;
  ours)    echo "reusing namespace $NAMESPACE" ;;
  foreign) die "namespace $NAMESPACE exists and does not carry app.kubernetes.io/managed-by=$SAMPLE; it belongs to something else. Set NAMESPACE in .env to a free name." ;;
esac

# ---- storage class: choose, never change ----
prov="$(kc_cluster get storageclass "$STORAGE_CLASS" -o jsonpath='{.provisioner}' 2>&1)" && {
  [[ "$prov" == "ebs.csi.eks.amazonaws.com" ]] \
    || die "StorageClass $STORAGE_CLASS exists with provisioner '$prov', not ebs.csi.eks.amazonaws.com. Set STORAGE_CLASS in .env to another name."
  echo "reusing StorageClass $STORAGE_CLASS"
} || {
  [[ "$prov" == *NotFound* ]] || die "could not read StorageClass $STORAGE_CLASS: $prov"
  render "$SAMPLE_DIR/deploy/storageclass.yaml" | kc_cluster create -f -
}

# ---- RBAC ----
render "$SAMPLE_DIR/deploy/rbac.yaml" | kc apply -f -

# ---- network policy: the API's addresses are read from the cluster ----
api_ips="$(kc_cluster get service kubernetes -n default -o jsonpath='{.spec.clusterIP}') $(kc_cluster get endpointslices -n default -l kubernetes.io/service-name=kubernetes -o jsonpath='{range .items[*].endpoints[*]}{.addresses[*]} {end}')"
cidrs=""
for ip in $api_ips; do
  [[ "$ip" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "the API address '$ip' is not an IPv4 address; this policy covers IPv4 clusters only"
  cidrs="${cidrs:+$cidrs$'\n'}        - $ip/32"
done
[[ -n "$cidrs" ]] || die "could not read the Kubernetes API addresses"
# The list goes to awk through the environment, as the repository asks.
BLOCK="$cidrs" awk '/<API_CIDR>/ { print ENVIRON["BLOCK"]; next } { print }' "$SAMPLE_DIR/deploy/networkpolicy.yaml" \
  | render /dev/stdin | kc apply -f -

# ---- controller ----
kc create configmap reaper-src --from-file=reaper.py="$SAMPLE_DIR/src/reaper.py" --dry-run=client -o yaml \
  | kc label --local -f - app.kubernetes.io/managed-by="$SAMPLE" -o yaml | kc apply -f -
render "$SAMPLE_DIR/deploy/reaper.yaml" | kc apply -f -
kc rollout restart deployment/sandbox-reaper >/dev/null
kc rollout status deployment/sandbox-reaper --timeout=300s

echo
echo "ready. The agent's cluster role needs the Kubernetes group strands-factory-eks:sandbox-client"
echo "on its EKS access entry (see the page). Namespace: $NAMESPACE, StorageClass: $STORAGE_CLASS."
