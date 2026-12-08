#!/usr/bin/env bash
# Remove what setup.sh created, and only what carries the ManagedBy=strands-stash mark.
# Exits non-zero when something was skipped or could not be checked.
set -uo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/common.sh"
load_env
SKIPPED=0
skip() { echo "  SKIPPED: $*" >&2; SKIPPED=1; }

say "checks"
preflight

say "namespace $NAMESPACE"
NS_OWNED=0
if kc get namespace "$NAMESPACE" >/dev/null 2>&1; then
  if [[ "$(kc get namespace "$NAMESPACE" -o jsonpath='{.metadata.labels.app\.kubernetes\.io/managed-by}')" == "$SAMPLE" ]]; then
    NS_OWNED=1
  else
    skip "namespace $NAMESPACE is not labeled app.kubernetes.io/managed-by=$SAMPLE, so its contents are left alone"
  fi
fi
if [[ $NS_OWNED == 1 ]]; then
  kc -n "$NAMESPACE" delete pod strands-stash ordinary --ignore-not-found --wait=true
  kc -n "$NAMESPACE" delete configmap stash-configs --ignore-not-found
  kc -n "$NAMESPACE" delete serviceaccount strands-stash --ignore-not-found
fi

say "Pod Identity association"
ids="$(aws eks list-pod-identity-associations --cluster-name "$CLUSTER_NAME" --namespace "$NAMESPACE" \
  --service-account strands-stash --query 'associations[].associationId' --output text)" ||
  { skip "could not list the Pod Identity associations"; ids=""; }
for id in $ids; do
  if [[ "$(aws eks describe-pod-identity-association --cluster-name "$CLUSTER_NAME" --association-id "$id" \
      --query 'association.tags.ManagedBy' --output text)" == "$SAMPLE" ]]; then
    aws eks delete-pod-identity-association --cluster-name "$CLUSTER_NAME" --association-id "$id" >/dev/null ||
      skip "association $id"
  else
    skip "association $id is not marked ManagedBy=$SAMPLE"
  fi
done

say "role $ROLE_NAME"
if aws_exists NoSuchEntity iam get-role --role-name "$ROLE_NAME" --output json >"$TMP_DIR/role.json"; then
  if [[ "$(jq -r '.Role.Tags[]? | select(.Key=="ManagedBy") | .Value' "$TMP_DIR/role.json")" == "$SAMPLE" ]]; then
    aws iam delete-role-policy --role-name "$ROLE_NAME" --policy-name strands-stash || skip "role policy"
    aws iam delete-role --role-name "$ROLE_NAME" || skip "role $ROLE_NAME"
  else
    skip "role $ROLE_NAME is not marked ManagedBy=$SAMPLE"
  fi
else
  echo "  already gone"
fi

say "AgentCore Memory"
for id in $(aws bedrock-agentcore-control list-memories --query "memories[?status!='DELETING'].id" --output text); do
  [[ "$id" == "$MEMORY_NAME"-* ]] || continue
  arn="$(aws bedrock-agentcore-control get-memory --memory-id "$id" --query memory.arn --output text)"
  if [[ "$(aws bedrock-agentcore-control list-tags-for-resource --resource-arn "$arn" \
      --query 'tags.ManagedBy' --output text)" == "$SAMPLE" ]]; then
    aws bedrock-agentcore-control delete-memory --memory-id "$id" >/dev/null || skip "memory $id"
    # The name stays taken until the deletion finishes.
    for _ in $(seq 1 60); do
      aws bedrock-agentcore-control get-memory --memory-id "$id" >/dev/null 2>&1 || break
      sleep 10
    done
  else
    skip "memory $id is not marked ManagedBy=$SAMPLE"
  fi
done

say "ECR repository $REPOSITORY"
if aws_exists RepositoryNotFoundException ecr describe-repositories --repository-names "$REPOSITORY" \
    --output json >"$TMP_DIR/repo.json"; then
  arn="$(jq -r '.repositories[0].repositoryArn' "$TMP_DIR/repo.json")"
  if [[ "$(aws ecr list-tags-for-resource --resource-arn "$arn" \
      --query "tags[?Key=='ManagedBy'].Value | [0]" --output text)" == "$SAMPLE" ]]; then
    aws ecr delete-repository --repository-name "$REPOSITORY" --force >/dev/null || skip "repository"
  else
    skip "repository $REPOSITORY is not marked ManagedBy=$SAMPLE"
  fi
else
  echo "  already gone"
fi

if [[ $NS_OWNED == 1 ]]; then
  say "namespace"
  kc delete namespace "$NAMESPACE" --wait=true || skip "namespace $NAMESPACE"
fi
rm -f "$STATE_FILE"
[[ $SKIPPED == 0 ]] && echo "clean up complete" || { echo "clean up INCOMPLETE" >&2; exit 1; }
