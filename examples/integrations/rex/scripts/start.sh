#!/usr/bin/env bash
# Start the developer's pod: install the rex-developer release (Sandbox, workspace volume and claim,
# keys, ssh Service) and wait until Rex and sshd answer. The workspace and the saved Rex state come
# back from S3 Files. Needs setup.sh to have run. The release's values are in tmp/rex/values-<name>.json.
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/common.sh"
load_env
require_helm4
[[ -n "${ACCOUNT_ID:-}" ]] || preflight >/dev/null
require_runtimeclass
require_namespace
if release_present "$DEVELOPER"; then
  # A release whose install failed or never finished is not a running developer.
  [[ "$RELEASE_STATUS" == deployed ]] ||
    die "release $DEVELOPER is $RELEASE_STATUS, not deployed; run stop.sh, then start.sh"
  echo "  release $DEVELOPER exists; stop.sh uninstalls it, suspend.sh and resume.sh change its pod"; exit 0
fi
volume_ok || true   # a volume that is not this blueprint's stops the script here; absent is the normal case
kc -n "$NAMESPACE" get agentgatewaymodels -l app.kubernetes.io/part-of="$SAMPLE" -o json >"$TMP_DIR/models.json" ||
  die "could not list the gateway's model names; run setup.sh first"
models_ok "$TMP_DIR/models.json"
[[ "$WEB_SEARCH" != on ]] || kc_present gateway.gateway.networking.k8s.io rex-search -n "$NAMESPACE" ||
  die "WEB_SEARCH is on and the search proxy rex-search is not in $NAMESPACE; run setup.sh first, or set WEB_SEARCH=off in .env"
write_values false
start=$(date +%s.%N)
# upgrade --install (the blueprint's one install form) on a release confirmed absent above, so it installs.
hm_install "$DEVELOPER" "$DEVELOPER_CHART" "${VALUES_ARGS[@]}" --wait --timeout 15m >"$TMP_DIR/install-$DEVELOPER.out" ||
  die "helm could not install $DEVELOPER (see $TMP_DIR/install-$DEVELOPER.out)"
kc -n "$NAMESPACE" wait "sandbox/$SANDBOX" --for=condition=Ready --timeout=900s >/dev/null
kc -n "$NAMESPACE" wait "pod/$SANDBOX" --for=condition=Ready --timeout=900s >/dev/null
printf '  pod %s Ready %.0f s after helm install started, on node %s\n' "$SANDBOX" \
  "$(awk -v a="$(date +%s.%N)" -v b="$start" 'BEGIN{print a-b}')" \
  "$(kc -n "$NAMESPACE" get pod "$SANDBOX" -o jsonpath='{.spec.nodeName}')"
kc -n "$NAMESPACE" logs "$SANDBOX" -c rex | grep '^\[rex-pod' || true
