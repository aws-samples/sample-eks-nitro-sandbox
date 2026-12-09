#!/usr/bin/env bash
# Start the pods this blueprint reads PCR17 from.
#
#   KUBE_CONTEXT=<your context> ./scripts/setup.sh
#
# Nine small pods in one namespace, each running src/read_pcr17.py:
#   iso-generated     isolated-sandbox, annotation from the policy generator
#   iso-uncompressed  the same envelope, base64 only (no gzip)
#   iso-spaced        the same envelope with different whitespace, base64 + gzip
#   iso-changed       isolated-sandbox, a different policy (exec denied)
#   iso-none          isolated-sandbox, no policy annotation
#   iso-permit-all    isolated-sandbox, the permit-all envelope as the annotation, and a
#                     pod spec that differs from iso-none (an environment variable, a hostname)
#   conf-permit-all   confidential-sandbox, the same permit-all annotation
#   conf-generated    confidential-sandbox, annotation from the generator
#   ordinary          an ordinary pod, for comparison
#
# The generator's command is eks-nitro-sandbox-genpolicy in the Amazon EKS User Guide;
# set GENPOLICY if your copy is named differently. The blueprint creates no AWS resources.
# The rendered pods and the generator's output are written to the repository's tmp/.
set -euo pipefail

SAMPLE_DIR="$(cd "$(dirname "$0")/.." && pwd)"
REPO_ROOT="$(cd "$SAMPLE_DIR/../../.." && pwd)"
TMP_DIR="$REPO_ROOT/tmp/pcr17-from-annotation"
NAMESPACE="${NAMESPACE:-pcr17-sample}"
MARK="pcr17-from-annotation"
GENPOLICY="${GENPOLICY:-eks-nitro-sandbox-genpolicy}"
KUBE_CONTEXT="${KUBE_CONTEXT:-}"

die() { echo "ERROR: $*" >&2; exit 1; }
[[ -n "$KUBE_CONTEXT" ]] || die "set KUBE_CONTEXT to your cluster's context (kubectl config get-contexts); this script never uses the current context"
kc() { kubectl --context "$KUBE_CONTEXT" "$@"; }
for c in jq kubectl python3 gzip base64 "$GENPOLICY"; do
  command -v "$c" >/dev/null 2>&1 || die "$c is required"
done
mkdir -p "$TMP_DIR"

echo "== 1/4 check the cluster =="
for rc in isolated-sandbox confidential-sandbox; do
  kc get runtimeclass "$rc" >/dev/null 2>&1 \
    || die "runtime class $rc not found on context $KUBE_CONTEXT; run the Getting started blueprints' setup first"
done
echo "  context $KUBE_CONTEXT has both runtime classes"

echo "== 2/4 namespace $NAMESPACE =="
# Create it only when absent; reuse it only when it carries this blueprint's mark.
if ! ns_out="$(kc get namespace "$NAMESPACE" --ignore-not-found \
  -o jsonpath='{.metadata.name}{"|"}{.metadata.labels.app\.kubernetes\.io/managed-by}')"; then
  die "could not determine whether namespace $NAMESPACE exists; created nothing"
fi
if [[ -z "$ns_out" ]]; then
  kc create --dry-run=client --validate=false -o json -f "$SAMPLE_DIR/deploy/namespace.yaml" \
    | jq --arg n "$NAMESPACE" '.metadata.name = $n' | kc create -f -
elif [[ "${ns_out#*|}" != "$MARK" ]]; then
  die "namespace $NAMESPACE exists and is not this blueprint's; created nothing. Set NAMESPACE to an unused name."
else
  echo "  reusing namespace $NAMESPACE"
fi

# render <pod name> <runtime class or ordinary> [extra jq filter] -> $TMP_DIR/<pod name>.json
render() {
  local rc_filter='.spec.runtimeClassName = $rc'
  [[ "$2" == ordinary ]] && rc_filter='del(.spec.runtimeClassName) | del(.metadata.annotations["sandbox.amazonaws.com/network-isolated"])'
  [[ -n "${3:-}" ]] && rc_filter="$rc_filter | $3"
  kc create --dry-run=client --validate=false -o json -f "$SAMPLE_DIR/deploy/pod.yaml" \
    | jq --arg n "$1" --arg ns "$NAMESPACE" --arg rc "$2" --rawfile reader "$SAMPLE_DIR/src/read_pcr17.py" \
      ".metadata.name = \$n | .metadata.namespace = \$ns | .spec.containers[0].command[2] = \$reader | $rc_filter" \
    > "$TMP_DIR/$1.json"
}
# annotate <pod name> <file holding the annotation value>
annotate() {
  jq --rawfile v "$2" '.metadata.annotations["sandbox.amazonaws.com/policy"] = ($v | rtrimstr("\n"))' \
    "$TMP_DIR/$1.json" > "$TMP_DIR/$1.tmp" && mv "$TMP_DIR/$1.tmp" "$TMP_DIR/$1.json"
}
# generate <pod name> <generator options...>: manifest in YAML form for the generator
generate() {
  local pod="$1"; shift
  jq . "$TMP_DIR/$pod.json" > "$TMP_DIR/$pod.manifest.json"
  "$GENPOLICY" "$@" --output-file-b64 "$TMP_DIR/$pod.annotation" "$TMP_DIR/$pod.manifest.json" \
    > "$TMP_DIR/$pod.genpolicy.log"
  # The line after the heading is the generator's predicted PCR17.
  awk '/^--- Predicted PCR17 ---$/ {getline; print; exit}' "$TMP_DIR/$pod.genpolicy.log" > "$TMP_DIR/$pod.predicted"
  [[ -s "$TMP_DIR/$pod.annotation" && -s "$TMP_DIR/$pod.predicted" ]] || die "the generator wrote no policy for $pod; see $TMP_DIR/$pod.genpolicy.log"
}

echo "== 3/4 generate the policies and render the pods =="
render iso-generated isolated-sandbox
generate iso-generated --profile isolated
render iso-changed isolated-sandbox
generate iso-changed --profile isolated --deny-exec
render conf-generated confidential-sandbox
generate conf-generated --profile "$SAMPLE_DIR/policy/confidential-profile.yaml"

# The same envelope in two other encodings, built from the decoded bytes of the first.
base64 --decode < "$TMP_DIR/iso-generated.annotation" | gzip -dc > "$TMP_DIR/envelope.json"
render iso-uncompressed isolated-sandbox
base64 -w0 < "$TMP_DIR/envelope.json" > "$TMP_DIR/iso-uncompressed.annotation"
render iso-spaced isolated-sandbox
jq . "$TMP_DIR/envelope.json" | gzip -9n | base64 -w0 > "$TMP_DIR/iso-spaced.annotation"
render iso-none isolated-sandbox
render ordinary ordinary
# The permit-all envelope as an explicit annotation, on two pods: iso-permit-all, whose spec
# differs from iso-none's (a hostname, an environment variable), and conf-permit-all, which
# differs in runtime class.
python3 -c 'import sys; sys.path.insert(0, sys.argv[1]); import pcr17; sys.stdout.write(pcr17.PERMIT_ALL)' \
  "$SAMPLE_DIR/scripts" | base64 -w0 > "$TMP_DIR/permit-all.annotation"
render iso-permit-all isolated-sandbox '.spec.hostname = "another-host" | .spec.containers[0].env = [{name: "EXAMPLE_SETTING", value: "different"}]'
render conf-permit-all confidential-sandbox
for pod in iso-permit-all conf-permit-all; do cp "$TMP_DIR/permit-all.annotation" "$TMP_DIR/$pod.annotation"; done
for pod in iso-generated iso-changed conf-generated iso-uncompressed iso-spaced iso-permit-all conf-permit-all; do
  annotate "$pod" "$TMP_DIR/$pod.annotation"
done
echo "  rendered pods and annotations are in $TMP_DIR"

echo "== 4/4 start the pods =="
pods=(iso-generated iso-uncompressed iso-spaced iso-changed iso-none iso-permit-all conf-generated conf-permit-all ordinary)
# A pod's policy annotation cannot change, so a pod left from an earlier run is replaced.
for pod in "${pods[@]}"; do
  kc delete pod "$pod" -n "$NAMESPACE" --ignore-not-found --wait=true --timeout=5m >/dev/null
  kc apply -f "$TMP_DIR/$pod.json" >/dev/null
done
for pod in "${pods[@]}"; do
  kc wait "pod/$pod" -n "$NAMESPACE" --for=condition=Ready --timeout=15m \
    || { kc describe pod "$pod" -n "$NAMESPACE" | tail -25; die "$pod did not become Ready"; }
done
echo
echo "All pods are Ready. Next: KUBE_CONTEXT=$KUBE_CONTEXT ./scripts/verify.sh"
