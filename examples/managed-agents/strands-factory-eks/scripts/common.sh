#!/usr/bin/env bash
# Shared settings and guards for the strands-factory-eks scripts. Sourced, never run.
#
# Every kubectl call goes through kc(), which pins --context and --namespace, so a run
# never depends on the machine's current context. Written for bash 3.2 and POSIX tools.
set -euo pipefail

SAMPLE=strands-factory-eks
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SAMPLE_DIR="$(cd "$HERE/.." && pwd)"

# .env gives defaults; a value already in the environment wins.
if [[ -f "$SAMPLE_DIR/.env" ]]; then
  while IFS='=' read -r _k _v; do
    case "$_k" in
      KUBE_CONTEXT)     KUBE_CONTEXT="${KUBE_CONTEXT:-$_v}" ;;
      NAMESPACE)        NAMESPACE="${NAMESPACE:-$_v}" ;;
      STORAGE_CLASS)    STORAGE_CLASS="${STORAGE_CLASS:-$_v}" ;;
      IDLE_SECONDS)     IDLE_SECONDS="${IDLE_SECONDS:-$_v}" ;;
      TTL_SECONDS)      TTL_SECONDS="${TTL_SECONDS:-$_v}" ;;
    esac
  done < <(grep -E '^(KUBE_CONTEXT|NAMESPACE|STORAGE_CLASS|IDLE_SECONDS|TTL_SECONDS)=' "$SAMPLE_DIR/.env")
fi

KUBE_CONTEXT="${KUBE_CONTEXT:-}"
NAMESPACE="${NAMESPACE:-strands-factory}"
STORAGE_CLASS="${STORAGE_CLASS:-strands-factory-gp3}"
IDLE_SECONDS="${IDLE_SECONDS:-3600}"
TTL_SECONDS="${TTL_SECONDS:-432000}"
INTERVAL_SECONDS="${INTERVAL_SECONDS:-60}"
IMAGE="${IMAGE:-public.ecr.aws/docker/library/python:3.12-bookworm}"
REAPER_IMAGE="${REAPER_IMAGE:-public.ecr.aws/docker/library/python:3.12-slim}"

die() { echo "error: $*" >&2; exit 1; }

# A value that goes into `sed s|<X>|$value|` or into a Kubernetes name must be plain.
for _pair in "NAMESPACE=$NAMESPACE" "STORAGE_CLASS=$STORAGE_CLASS"; do
  [[ "${_pair#*=}" =~ ^[a-z0-9]([-a-z0-9]*[a-z0-9])?$ ]] || die "${_pair%%=*} must be a lowercase DNS label, got '${_pair#*=}'"
done
for _pair in "IDLE_SECONDS=$IDLE_SECONDS" "TTL_SECONDS=$TTL_SECONDS" "INTERVAL_SECONDS=$INTERVAL_SECONDS"; do
  [[ "${_pair#*=}" =~ ^[0-9]+$ ]] || die "${_pair%%=*} must be a whole number of seconds, got '${_pair#*=}'"
done
for _pair in "IMAGE=$IMAGE" "REAPER_IMAGE=$REAPER_IMAGE"; do
  [[ "${_pair#*=}" =~ ^[A-Za-z0-9./:_@-]+$ ]] || die "${_pair%%=*} has a character that is not allowed in an image name"
done

for _c in kubectl sed grep; do command -v "$_c" >/dev/null 2>&1 || die "missing required command: $_c"; done

# Pin the context: use KUBE_CONTEXT, else the one that is current right now, and say which.
if [[ -z "$KUBE_CONTEXT" ]]; then
  KUBE_CONTEXT="$(kubectl config current-context)" || die "no current kubectl context; set KUBE_CONTEXT in .env"
fi
echo "using kubectl context: $KUBE_CONTEXT, namespace: $NAMESPACE"

kc() { kubectl --context "$KUBE_CONTEXT" --namespace "$NAMESPACE" "$@"; }
kc_cluster() { kubectl --context "$KUBE_CONTEXT" "$@"; }

# Fill the placeholders of a manifest.
render() {
  sed -e "s|<NAMESPACE>|$NAMESPACE|g" -e "s|<STORAGE_CLASS>|$STORAGE_CLASS|g" -e "s|<IMAGE>|$IMAGE|g" \
      -e "s|<REAPER_IMAGE>|$REAPER_IMAGE|g" -e "s|<IDLE_SECONDS>|$IDLE_SECONDS|g" \
      -e "s|<TTL_SECONDS>|$TTL_SECONDS|g" -e "s|<INTERVAL_SECONDS>|$INTERVAL_SECONDS|g" "$1"
}

# True when the namespace exists and carries the sample's label. Fails (returns 2) when the
# lookup itself fails, which is "could not determine", never "absent".
namespace_state() {
  local out
  out="$(kc_cluster get namespace "$NAMESPACE" -o jsonpath='{.metadata.labels.app\.kubernetes\.io/managed-by}' 2>&1)" && {
    [[ "$out" == "$SAMPLE" ]] && { echo ours; return 0; }
    echo foreign; return 0
  }
  [[ "$out" == *"(NotFound): namespaces \"$NAMESPACE\" not found"* ]] && { echo absent; return 0; }
  echo "could not read namespace $NAMESPACE: $out" >&2
  return 2
}
