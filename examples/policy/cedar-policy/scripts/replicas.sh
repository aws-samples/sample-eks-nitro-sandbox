#!/usr/bin/env bash
# Run the replicas of deploy/deployment.yaml under one generated Cedar policy.
#
#   ./scripts/replicas.sh fixed        # spec.hostname is set: the policy pins it exactly
#   ./scripts/replicas.sh prefix       # no spec.hostname: the policy matches the name prefix
#   ./scripts/replicas.sh statefulset  # the same pod template as a StatefulSet, no spec.hostname
#   ./scripts/replicas.sh mismatch     # the "fixed" policy, pods started with another hostname
#
# Each run replaces the workload from the run before, in the sample's namespace
# (cedar-policy-sample, labelled as the sample's own; clean.sh deletes it). A run
# creates no AWS resources.
set -euo pipefail

SAMPLE_DIR="$(cd "$(dirname "$0")/.." && pwd)"
REPO_ROOT="$(cd "$SAMPLE_DIR/../../.." && pwd)"
TMP_DIR="$REPO_ROOT/tmp/cedar-policy"
NAMESPACE="${NAMESPACE:-cedar-policy-sample}"
# The Amazon EKS User Guide names the generator eks-nitro-sandbox-genpolicy; set
# GENPOLICY if your copy is named differently.
GENPOLICY="${GENPOLICY:-eks-nitro-sandbox-genpolicy}"
PROFILE="$SAMPLE_DIR/policy/confidential-profile.yaml"
MANIFEST="$SAMPLE_DIR/deploy/deployment.yaml"
NAME=cedar-replicas
KUBE_CONTEXT="${KUBE_CONTEXT:-}"

kc() { if [[ -n "$KUBE_CONTEXT" ]]; then kubectl --context "$KUBE_CONTEXT" "$@"; else kubectl "$@"; fi; }
die() { echo "ERROR: $*" >&2; exit 1; }

mode="${1:-}"
case "$mode" in
  fixed|prefix|statefulset|mismatch) ;;
  *) sed -n '2,7p' "$0"; exit 2 ;;
esac
for c in base64 gzip jq kubectl sha256sum "$GENPOLICY"; do
  command -v "$c" >/dev/null 2>&1 || die "$c is required"
done
mkdir -p "$TMP_DIR"

# The workload this mode generates the policy from, rendered locally from the one
# committed manifest: "prefix" and "statefulset" drop spec.hostname, "statefulset"
# changes the kind.
# shellcheck disable=SC2016  # jq variables, expanded by jq
shape='.metadata.namespace = $ns'
case "$mode" in
  prefix) shape="$shape | del(.spec.template.spec.hostname)" ;;
  statefulset) shape="$shape | del(.spec.template.spec.hostname)
    | .kind = \"StatefulSet\" | .spec.serviceName = \"$NAME\" | del(.spec.strategy)" ;;
esac
workload="$TMP_DIR/replicas-$mode.workload.json"
kubectl create --dry-run=client --validate=false -o json -f "$MANIFEST" \
  | jq --arg ns "$NAMESPACE" "$shape" > "$workload"
kind="$(jq -r .kind "$workload")"

echo "== 1/3 generate one policy from the $kind ($mode) =="
"$GENPOLICY" --profile "$PROFILE" --output-file-b64 "$TMP_DIR/replicas-$mode.b64" "$workload" \
  > "$TMP_DIR/replicas-$mode.genpolicy.log" 2>&1 \
  || { cat "$TMP_DIR/replicas-$mode.genpolicy.log" >&2; die "the generator failed"; }
sed -n '/Predicted PCR17/,+1p' "$TMP_DIR/replicas-$mode.genpolicy.log"
base64 --decode "$TMP_DIR/replicas-$mode.b64" | gzip -dc > "$TMP_DIR/replicas-$mode.policy.json"
jq -r '.admission_policy, .runtime_policy' "$TMP_DIR/replicas-$mode.policy.json" \
  | grep 'context.hostname' | sed 's/^ *//; s/ &&$//; s/^/  the policy pins: /' | sort -u

echo "== 2/3 put that policy in the pod template =="
policy="$(tr -d '\r\n' < "$TMP_DIR/replicas-$mode.b64")"
# shellcheck disable=SC2016  # jq variables, expanded by jq
attach='.spec.template.metadata.annotations["sandbox.amazonaws.com/policy"] = $p'
[[ "$mode" == mismatch ]] && attach="$attach | .spec.template.spec.hostname = \"other-host\""
jq --arg p "$policy" "$attach" "$workload" > "$TMP_DIR/replicas-$mode.json"
echo "  pod template hostname: $(jq -r '.spec.template.spec.hostname // "<not set>"' "$TMP_DIR/replicas-$mode.json")"

echo "== 3/3 apply it and read the replicas =="
# Create the namespace only when absent, and use an existing one only if it is the sample's.
ns_state="$(kc get namespace "$NAMESPACE" --ignore-not-found \
  -o jsonpath='{.metadata.name}{"/"}{.metadata.labels.app\.kubernetes\.io/managed-by}')" \
  || die "could not determine whether namespace $NAMESPACE exists; changed nothing"
if [[ -z "$ns_state" ]]; then
  kubectl create --dry-run=client --validate=false -o json -f "$SAMPLE_DIR/deploy/namespace.yaml" \
    | jq --arg ns "$NAMESPACE" '.metadata.name = $ns' | kc apply -f -
elif [[ "$ns_state" != "$NAMESPACE/cedar-policy-sample" ]]; then
  die "namespace $NAMESPACE exists and is not this sample's; changed nothing"
fi
# One workload at a time: a pod's policy annotation cannot change, so replace, never update.
kc delete deployment,statefulset "$NAME" -n "$NAMESPACE" --ignore-not-found --wait=true --timeout=5m >/dev/null
kc wait pod -n "$NAMESPACE" -l "app.kubernetes.io/name=$NAME" --for=delete --timeout=5m >/dev/null 2>&1 || true
kc apply -f "$TMP_DIR/replicas-$mode.json"
wait_for=10m
[[ "$mode" == mismatch ]] && wait_for=2m
kc rollout status "${kind,,}/$NAME" -n "$NAMESPACE" --timeout="$wait_for" || echo "  (not all replicas became Ready)"

echo
printf '%-32s %-8s %-17s %-32s %s\n' POD PHASE POLICY-SHA256 HOSTNAME-IN-GUEST IFACES
kc get pods -n "$NAMESPACE" -l "app.kubernetes.io/name=$NAME" -o json | jq -r '.items[]
  | [.metadata.name, .status.phase, .metadata.annotations["sandbox.amazonaws.com/policy"]] | @tsv' \
| while IFS=$'\t' read -r pod phase ann; do
    sha="$(printf %s "$ann" | sha256sum | cut -c1-16)"
    log="$(kc logs "$pod" -n "$NAMESPACE" -c main 2>/dev/null || true)"
    host="$(sed -n 's/^hostname: //p' <<<"$log")"
    ifaces="$(sed -n 's/^ifaces: //p' <<<"$log")"
    printf '%-32s %-8s %-17s %-32s %s\n' "$pod" "$phase" "$sha" "${host:-<did not start>}" "$ifaces"
    if [[ -z "$host" ]]; then
      kc get events -n "$NAMESPACE" --field-selector "involvedObject.name=$pod" -o json \
        | jq -r '[.items[] | select(.type == "Warning") | .message
                  | capture("(?<d>policy denied [A-Za-z]+)").d] | unique[] | "  -> " + .'
    fi
  done
