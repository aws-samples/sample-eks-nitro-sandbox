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
label="$(ns_label "$NAMESPACE")" || exit 1
if [[ "$label" == "$SAMPLE" ]]; then
  NS_OWNED=1
elif [[ "$label" != ABSENT ]]; then
  skip "namespace $NAMESPACE is not labeled app.kubernetes.io/managed-by=$SAMPLE, so its contents are left alone"
fi
if [[ $NS_OWNED == 1 ]]; then
  kc -n "$NAMESPACE" delete pod strands-stash strands-stash-box ordinary --ignore-not-found --wait=true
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

say "AgentCore Gateway"
GW_IDS="$(aws bedrock-agentcore-control list-gateways --query "items[?name=='$GATEWAY_NAME'].gatewayId" --output text)" ||
  { skip "could not list the Gateways"; GW_IDS=""; }
for id in $GW_IDS; do
  arn="$(aws bedrock-agentcore-control get-gateway --gateway-identifier "$id" --query gatewayArn --output text)" || { skip "gateway $id"; continue; }
  if [[ "$(aws bedrock-agentcore-control list-tags-for-resource --resource-arn "$arn" --query 'tags.ManagedBy' --output text)" != "$SAMPLE" ]]; then
    skip "Gateway $id is not marked ManagedBy=$SAMPLE"
    continue
  fi
  for target in $(aws bedrock-agentcore-control list-gateway-targets --gateway-identifier "$id" --query 'items[].targetId' --output text); do
    aws bedrock-agentcore-control delete-gateway-target --gateway-identifier "$id" --target-id "$target" >/dev/null || skip "target $target"
  done
  # A Gateway cannot be deleted while a target is still being deleted.
  for _ in $(seq 1 30); do
    [[ -z "$(aws bedrock-agentcore-control list-gateway-targets --gateway-identifier "$id" --query 'items[].targetId' --output text)" ]] && break
    sleep 5
  done
  aws bedrock-agentcore-control delete-gateway --gateway-identifier "$id" >/dev/null || skip "gateway $id"
done

say "role $GATEWAY_ROLE_NAME"
if aws_exists NoSuchEntity iam get-role --role-name "$GATEWAY_ROLE_NAME" --output json >"$TMP_DIR/gwrole.json"; then
  if [[ "$(jq -r '.Role.Tags[]? | select(.Key=="ManagedBy") | .Value' "$TMP_DIR/gwrole.json")" == "$SAMPLE" ]]; then
    aws iam delete-role-policy --role-name "$GATEWAY_ROLE_NAME" --policy-name strands-stash-gateway || skip "gateway role policy"
    aws iam delete-role --role-name "$GATEWAY_ROLE_NAME" || skip "role $GATEWAY_ROLE_NAME"
  else
    skip "role $GATEWAY_ROLE_NAME is not marked ManagedBy=$SAMPLE"
  fi
else
  echo "  already gone"
fi

say "AgentCore Memory"
ids="$(memory_ids all)" || exit 1
for id in $ids; do
  # A memory listed as DELETING can be gone by now; any other failed lookup stops the script.
  aws_exists ResourceNotFoundException bedrock-agentcore-control get-memory --memory-id "$id" \
    --query '[memory.arn, memory.status]' --output text >"$TMP_DIR/memory.txt" || continue
  read -r arn status <"$TMP_DIR/memory.txt"
  if [[ "$(aws bedrock-agentcore-control list-tags-for-resource --resource-arn "$arn" \
      --query 'tags.ManagedBy' --output text)" != "$SAMPLE" ]]; then
    skip "memory $id is not marked ManagedBy=$SAMPLE"
    continue
  fi
  if [[ "$status" != DELETING ]]; then
    aws bedrock-agentcore-control delete-memory --memory-id "$id" >/dev/null || skip "memory $id"
  fi
  # The name stays taken until the deletion finishes.
  for _ in $(seq 1 60); do
    aws_exists ResourceNotFoundException bedrock-agentcore-control get-memory --memory-id "$id" >/dev/null || break
    sleep 10
  done
  ! aws_exists ResourceNotFoundException bedrock-agentcore-control get-memory --memory-id "$id" >/dev/null ||
    skip "memory $id is still being deleted after ten minutes"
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
if [[ $SKIPPED == 0 ]]; then echo "clean up complete"; else echo "clean up INCOMPLETE" >&2; exit 1; fi
