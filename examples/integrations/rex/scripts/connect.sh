#!/usr/bin/env bash
# Reach the developer's sshd from this machine, with nothing published: kubectl port-forward on
# 127.0.0.1 only. Leave it running while Rex for Mac is connected; Ctrl+C ends it.
#   ./scripts/connect.sh [local port]      # default 2222
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/common.sh"
load_env
KUBE_CONTEXT="${KUBE_CONTEXT:-$(kubectl config current-context)}"
require_namespace
port="${1:-2222}"
[[ "$port" =~ ^[0-9]+$ ]] || die "the local port must be a number"
echo "In Rex for Mac, add the host ssh://rex1@127.0.0.1:$port (key: the one for $SSH_PUBLIC_KEY_FILE)"
exec kubectl --context "$KUBE_CONTEXT" -n "$NAMESPACE" port-forward --address 127.0.0.1 "service/$SANDBOX-ssh" "$port:2222"
