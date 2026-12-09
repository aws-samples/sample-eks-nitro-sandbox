#!/usr/bin/env bash
# Read PCR17 from each pod's own attestation document and compare it with the value
# computed from the pod's annotation alone (scripts/pcr17.py) and, where the generator made
# the annotation, with the generator's prediction. Exits 1 on any disagreement.
#
#   KUBE_CONTEXT=<your context> ./scripts/verify.sh
set -euo pipefail

SAMPLE_DIR="$(cd "$(dirname "$0")/.." && pwd)"
REPO_ROOT="$(cd "$SAMPLE_DIR/../../.." && pwd)"
TMP_DIR="$REPO_ROOT/tmp/pcr17-from-annotation"
NAMESPACE="${NAMESPACE:-pcr17-sample}"
KUBE_CONTEXT="${KUBE_CONTEXT:-}"
PCR17="$SAMPLE_DIR/scripts/pcr17.py"

die() { echo "ERROR: $*" >&2; exit 1; }
[[ -n "$KUBE_CONTEXT" ]] || die "set KUBE_CONTEXT to your cluster's context; this script never uses the current context"
kc() { kubectl --context "$KUBE_CONTEXT" "$@"; }

pods=(iso-generated iso-uncompressed iso-spaced iso-changed iso-none iso-permit-all conf-generated conf-permit-all)
declare -A live
failed=0

# pcr17_of <annotation>: the value computed from the annotation alone ("" = no annotation).
pcr17_of() {
  if [[ -n "$1" ]]; then python3 "$PCR17" "$1"; else python3 "$PCR17" --no-annotation; fi
}

printf '%-17s %-11s %s\n' POD SOURCE "PCR17 (first 24 hex characters)"
for pod in "${pods[@]}"; do
  # The annotation as the cluster holds it: the only input to the computation.
  ann="$(kc get pod "$pod" -n "$NAMESPACE" -o jsonpath='{.metadata.annotations.sandbox\.amazonaws\.com/policy}')" \
    || die "could not read pod $pod"
  logs="$(kc logs "$pod" -n "$NAMESPACE")" || die "could not read the logs of $pod"
  live[$pod]="$(sed -n 's/^PCR17: *//p' <<<"$logs")"
  [[ "${live[$pod]}" =~ ^[0-9a-f]{96}$ ]] || die "$pod printed no PCR17: $(grep '^PCR17' <<<"$logs" || echo 'no PCR17 line')"
  # Only iso-none is meant to carry no annotation; a missing one anywhere else is a failed setup.
  [[ -n "$ann" || "$pod" == iso-none ]] || die "pod $pod has no policy annotation"
  [[ "$pod" != iso-none || -z "$ann" ]] || die "iso-none must carry no annotation"
  computed="$(pcr17_of "$ann")"
  printf '%-17s %-11s %s\n' "$pod" attested "${live[$pod]:0:24}"
  printf '%-17s %-11s %s\n' "" annotation "${computed:0:24}"
  [[ "$computed" == "${live[$pod]}" ]] || { echo "  MISMATCH: $pod attested PCR17 differs from the value computed from its annotation"; failed=1; }
  case "$pod" in iso-generated|iso-changed|conf-generated)
    [[ -s "$TMP_DIR/$pod.predicted" ]] || die "no generator prediction for $pod in $TMP_DIR; run setup.sh first" ;;
  esac
  if [[ -s "$TMP_DIR/$pod.predicted" ]]; then
    predicted="$(cat "$TMP_DIR/$pod.predicted")"
    printf '%-17s %-11s %s\n' "" generator "${predicted:0:24}"
    [[ "$predicted" == "${live[$pod]}" ]] || { echo "  MISMATCH: $pod attested PCR17 differs from the generator's prediction"; failed=1; }
  fi
done

echo
echo "== a mismatch is refused =="
# iso-changed has a different policy, so its attested value must not satisfy the check
# against iso-generated's annotation.
ann_a="$(kc get pod iso-generated -n "$NAMESPACE" -o jsonpath='{.metadata.annotations.sandbox\.amazonaws\.com/policy}')"
rc=0
err="$(python3 "$PCR17" "$ann_a" --expect "${live[iso-changed]}" 2>&1 >/dev/null)" || rc=$?
if (( rc == 1 )) && [[ "$err" == MISMATCH* ]]; then
  echo "  refused: iso-changed's attested PCR17 is not the value iso-generated's annotation gives"
else
  echo "  FAIL: expected the check to refuse with exit 1, got exit $rc"; failed=1
fi

echo
echo "== which pods share a PCR17 =="
for pod in "${pods[@]}"; do printf '%s %s\n' "${live[$pod]}" "$pod"; done | sort | \
  awk '{group[$1]=group[$1] (group[$1] ? ", " : "") $2} END {for (k in group) print substr(k, 1, 24) "  " group[k]}' | sort -k2

echo
echo "== where each pod ran =="
for pod in iso-generated conf-generated ordinary; do
  echo "-- $pod"
  kc logs "$pod" -n "$NAMESPACE" | grep -E '^(kernel|disks|ifaces|addrs|routes|dns):'
done
echo
if (( failed == 0 )); then
  echo "verify: every attested PCR17 equals the value computed from its annotation"
else
  echo "verify: FAILED"; exit 1
fi
