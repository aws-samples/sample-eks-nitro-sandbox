#!/usr/bin/env bash
# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
# Migrate the workload from a community runtime (Kata with QEMU, or gVisor) to Nitro
# sandboxes, then remove both community node groups.
#
#   1. Patch runtimeClassName, the node selector, the Nitro annotations and RUNTIME_NAME on
#      the Deployments (the app and the two neighbours). The patch sets every field it
#      changes to a fixed value, so it works from either source runtime.
#   2. Wait for the app rollout. The new pod starts on a Nitro node and must pass its probe
#      before the old pod goes (maxUnavailable 0).
#   3. Cordon the nodes of each community node group, drain them, and delete the group.
#
# The script touches only what the sample created. It stops unless the namespace has the label
# ManagedBy=migrate-to-eks-nitro-sandbox, and it deletes only a node group with the tag
# ManagedBy=migrate-to-eks-nitro-sandbox. Terraform sets both.
#
# With --dry-run nothing changes: kubectl patches and drains use --dry-run=server, and the
# other steps are printed and not run.
#
# Usage: scripts/migrate.sh --cluster NAME [--namespace NS] [--region R]
#                           [--node-group NAME]... [--dry-run]
#   --node-group may be repeated. The default is both: kata-qemu and gvisor-runsc.
set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
patches="$here/../manifests/nitro-sandbox"

cluster=""
namespace="tool-runner"
node_groups=()
region="${AWS_REGION:-us-west-2}"
dry_run=false

usage() {
  sed -n '4,/^set -euo/p' "$0" | sed '$d' | sed 's/^# \{0,1\}//'
}

while [ "$#" -gt 0 ]; do
  case "$1" in
    --cluster) cluster="${2:?--cluster needs a value}"; shift 2 ;;
    --namespace) namespace="${2:?--namespace needs a value}"; shift 2 ;;
    --node-group) node_groups+=("${2:?--node-group needs a value}"); shift 2 ;;
    --region) region="${2:?--region needs a value}"; shift 2 ;;
    --dry-run) dry_run=true; shift ;;
    -h | --help) usage; exit 0 ;;
    *) echo "unknown option: $1" >&2; usage >&2; exit 2 ;;
  esac
done
[ -n "$cluster" ] || { echo "--cluster is required" >&2; exit 2; }
[ "${#node_groups[@]}" -gt 0 ] || node_groups=(kata-qemu gvisor-runsc)

drain_log="$(mktemp)"
trap 'rm -f "$drain_log"' EXIT

say() { printf '\n== %s\n' "$*"; }
# Run a command, or only print it with --dry-run.
act() {
  if $dry_run; then
    printf 'DRY RUN, not run: %s\n' "$*"
  else
    "$@"
  fi
}
dry_flag=()
if $dry_run; then dry_flag=(--dry-run=server); fi

command -v kubectl >/dev/null || { echo "kubectl is not installed" >&2; exit 1; }
command -v aws >/dev/null || { echo "the AWS CLI is not installed" >&2; exit 1; }

# The kubectl context must point at this cluster. A wrong context would patch another one.
api_endpoint="$(aws eks describe-cluster --region "$region" --name "$cluster" --query cluster.endpoint --output text)"
context_server="$(kubectl config view --minify -o jsonpath='{.clusters[0].cluster.server}')"
if [ "$api_endpoint" != "$context_server" ]; then
  echo "the kubectl context points at $context_server, not at cluster '$cluster' ($api_endpoint)" >&2
  exit 1
fi

# Check the mark before any change: the namespace must carry the label Terraform sets.
mark="migrate-to-eks-nitro-sandbox"
ns_mark="$(kubectl get namespace "$namespace" -o jsonpath='{.metadata.labels.ManagedBy}')" || {
  echo "could not read namespace '$namespace'; stopping" >&2
  exit 1
}
if [ "$ns_mark" != "$mark" ]; then
  echo "namespace '$namespace' does not have the label ManagedBy=$mark; stopping" >&2
  exit 1
fi

if $dry_run; then say "dry run: nothing will change"; fi

# ----------------------------------------------------------------------- 1. patch
say "1/3 patch the Deployments to run in Nitro sandboxes"
source_runtime="$(kubectl --namespace "$namespace" get deployment tool-runner \
  -o jsonpath='{.spec.template.spec.runtimeClassName}')"
echo "the app runs with runtimeClassName '$source_runtime' now"
kubectl --namespace "$namespace" patch deployment tool-runner --type strategic \
  --patch-file "$patches/app.patch" ${dry_flag[@]+"${dry_flag[@]}"}
for name in neighbour-low neighbour-high; do
  kubectl --namespace "$namespace" patch deployment "$name" --type json \
    --patch-file "$patches/neighbour.patch" ${dry_flag[@]+"${dry_flag[@]}"}
done

# ----------------------------------------------------------------------- 2. rollout
say "2/3 wait for the app rollout"
if $dry_run; then
  echo "DRY RUN, not run: kubectl rollout status deployment/tool-runner"
else
  kubectl --namespace "$namespace" rollout status deployment/tool-runner --timeout=20m
  kubectl --namespace "$namespace" get pods -l app.kubernetes.io/name=tool-runner -o wide
fi

# ----------------------------------------------------------------------- 3. remove both groups
say "3/3 cordon, drain and delete the community node groups: ${node_groups[*]}"
for node_group in "${node_groups[@]}"; do
  echo "-- node group '$node_group'"
  if ! description="$(aws eks describe-nodegroup --region "$region" --cluster-name "$cluster" \
    --nodegroup-name "$node_group" --query nodegroup.tags.ManagedBy --output text 2>&1)"; then
    case "$description" in
      *ResourceNotFoundException*)
        echo "node group '$node_group' does not exist in cluster '$cluster'; skipped"
        continue ;;
      *)
        echo "could not describe node group '$node_group': $description" >&2
        exit 1 ;;
    esac
  fi
  if [ "$description" != "$mark" ]; then
    echo "node group '$node_group' does not have the tag ManagedBy=$mark; stopping" >&2
    exit 1
  fi
  nodes="$(kubectl get nodes -l "eks.amazonaws.com/nodegroup=$node_group" -o name)" || {
    echo "could not list the nodes of group '$node_group'; stopping" >&2
    exit 1
  }
  if [ -z "$nodes" ]; then
    echo "no node of group '$node_group' is in the cluster; nothing to cordon or drain"
  fi
  for node in $nodes; do
    act kubectl cordon "$node"
  done
  for node in $nodes; do
    # --force is not used: a pod that no controller owns must stop the drain.
    if ! kubectl drain "$node" --ignore-daemonsets --delete-emptydir-data --timeout=10m \
      ${dry_flag[@]+"${dry_flag[@]}"} 2>&1 | tee "$drain_log"; then
      if grep -q 'declare no controller' "$drain_log"; then
        echo "the drain stopped at a pod that no controller owns (named above). Pods that" \
          "'disk_test.py run' leaves behind are the usual cause: run" \
          "'python3 load/disk-test/disk_test.py cleanup', then run this script again." >&2
      fi
      exit 1
    fi
  done
  act aws eks delete-nodegroup --region "$region" --cluster-name "$cluster" --nodegroup-name "$node_group"
done
if ! $dry_run; then
  for node_group in "${node_groups[@]}"; do
    aws eks wait nodegroup-deleted --region "$region" --cluster-name "$cluster" \
      --nodegroup-name "$node_group"
  done
fi

say "done"
echo "Run 'terraform apply -var enable_kata=false -var enable_gvisor=false' in terraform/ to remove the rest of the community runtime resources."
