#!/usr/bin/env bash
# Start another session: its own access point on the S3 Files file system, its volume and claim,
# and a pod that mounts it.   ./scripts/session.sh session-b
# Safe to run again. It needs setup.sh to have run first.
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/common.sh"
source "$(dirname "${BASH_SOURCE[0]}")/s3files.sh"
load_env
[[ $# == 1 ]] || die "usage: session.sh <session id>"
preflight
[[ "$(ns_label "$NAMESPACE")" == "$SAMPLE" ]] || die "namespace $NAMESPACE is not this sample's; run setup.sh first"
IMAGE="$(state_get IMAGE)"; [[ -n "$IMAGE" ]] || die "no image recorded; run setup.sh first"
s3f_session "$1"
if ! kc_present pod "strands-stash-$1" -n "$NAMESPACE"; then
  render "$SAMPLE_DIR/deploy/session-pod.yaml" | kc create -f -
fi
kc -n "$NAMESPACE" wait "pod/strands-stash-$1" --for=condition=Ready --timeout=600s
