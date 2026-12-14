#!/usr/bin/env bash
# Remove what setup.sh created, and only what carries the ManagedBy=strands-stash mark.
# Exits non-zero when something was skipped or could not be checked.
set -uo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/common.sh"
source "$(dirname "${BASH_SOURCE[0]}")/knowledge-base.sh"
source "$(dirname "${BASH_SOURCE[0]}")/s3files.sh"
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
  # The Sandboxes of step 24 first: each takes its pod and its claim with it.
  if crd="$(kc get crd sandboxes.agents.x-k8s.io --ignore-not-found -o name)"; then
    [[ -z "$crd" ]] || kc -n "$NAMESPACE" delete sandbox strands-stash-sbx-a strands-stash-sbx-b --ignore-not-found --wait=true || skip "the Sandboxes"
  else
    skip "could not determine whether agent-sandbox is installed"
  fi
  kc -n "$NAMESPACE" delete pod strands-stash strands-stash-box ordinary strands-stash-session-b --ignore-not-found --wait=true
  kc -n "$NAMESPACE" delete pvc stash-session-a stash-session-b --ignore-not-found --wait=true
  kc -n "$NAMESPACE" delete configmap stash-configs --ignore-not-found
  kc -n "$NAMESPACE" delete serviceaccount strands-stash --ignore-not-found
fi

say "session volumes"
if [[ "$label" == "$SAMPLE" || "$label" == ABSENT ]]; then
  for s in session-a session-b sbx-a sbx-b; do
    pv="strands-stash-$NAMESPACE-$s"
    if kc_present pv "$pv"; then
      if [[ "$(kc get pv "$pv" -o jsonpath='{.metadata.labels.app\.kubernetes\.io/managed-by}')" == "$SAMPLE" ]]; then
        kc delete pv "$pv" --wait=true || skip "volume $pv"
      else
        skip "volume $pv is not marked as this sample's"
      fi
    fi
  done
else
  skip "the session volumes of namespace $NAMESPACE are left alone"
fi

say "S3 Files storage"
s3f_down || SKIPPED=1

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
# The Gateway's role is deleted only when every Gateway of ours is confirmed gone.
GW_CLEAR=1
GW_IDS="$(aws bedrock-agentcore-control list-gateways --query "items[?name=='$GATEWAY_NAME'].gatewayId" --output text)" ||
  { skip "could not list the Gateways"; GW_IDS=""; GW_CLEAR=0; }
for id in $GW_IDS; do
  arn="$(aws bedrock-agentcore-control get-gateway --gateway-identifier "$id" --query gatewayArn --output text)" ||
    { skip "gateway $id"; GW_CLEAR=0; continue; }
  mark="$(aws bedrock-agentcore-control list-tags-for-resource --resource-arn "$arn" --query 'tags.ManagedBy' --output text)" ||
    { skip "could not read the tags of Gateway $id"; GW_CLEAR=0; continue; }
  if [[ "$mark" != "$SAMPLE" ]]; then
    skip "Gateway $id is not marked ManagedBy=$SAMPLE"; GW_CLEAR=0
    continue
  fi
  # Only the sample's own targets are deleted. Any other target keeps the Gateway.
  targets="$(aws bedrock-agentcore-control list-gateway-targets --gateway-identifier "$id" --query "items[?name=='web-search' || name=='managed-kb'].targetId" --output text)" ||
    { skip "could not list the targets of Gateway $id"; GW_CLEAR=0; continue; }
  for target in $targets; do
    aws bedrock-agentcore-control delete-gateway-target --gateway-identifier "$id" --target-id "$target" >/dev/null ||
      { skip "target $target"; GW_CLEAR=0; }
  done
  # A Gateway cannot be deleted while a target is still being deleted.
  left="x"
  for _ in $(seq 1 30); do
    left="$(aws bedrock-agentcore-control list-gateway-targets --gateway-identifier "$id" --query 'items[].targetId' --output text)" ||
      { left="x"; break; }
    [[ -z "$left" ]] && break
    sleep 5
  done
  if [[ -n "$left" ]]; then skip "Gateway $id still has targets, or they could not be listed"; GW_CLEAR=0; continue; fi
  aws bedrock-agentcore-control delete-gateway --gateway-identifier "$id" >/dev/null || { skip "gateway $id"; GW_CLEAR=0; continue; }
  for _ in $(seq 1 30); do
    aws_exists ResourceNotFoundException bedrock-agentcore-control get-gateway --gateway-identifier "$id" >/dev/null || break
    sleep 5
  done
  ! aws_exists ResourceNotFoundException bedrock-agentcore-control get-gateway --gateway-identifier "$id" >/dev/null ||
    { skip "Gateway $id is still being deleted"; GW_CLEAR=0; }
done

say "role $GATEWAY_ROLE_NAME"
if [[ $GW_CLEAR == 0 ]]; then
  skip "the Gateway role stays while a Gateway of the sample may still use it"
elif aws_exists NoSuchEntity iam get-role --role-name "$GATEWAY_ROLE_NAME" --output json >"$TMP_DIR/gwrole.json"; then
  if [[ "$(jq -r '.Role.Tags[]? | select(.Key=="ManagedBy") | .Value' "$TMP_DIR/gwrole.json")" == "$SAMPLE" ]]; then
    aws iam delete-role-policy --role-name "$GATEWAY_ROLE_NAME" --policy-name strands-stash-gateway || skip "gateway role policy"
    aws iam delete-role --role-name "$GATEWAY_ROLE_NAME" || skip "role $GATEWAY_ROLE_NAME"
  else
    skip "role $GATEWAY_ROLE_NAME is not marked ManagedBy=$SAMPLE"
  fi
else
  echo "  already gone"
fi

say "knowledge base"
delete_kb || SKIPPED=1

say "AgentCore Memory"
ids="$({ memory_ids all; memory_ids all "$TEAM_MEMORY_NAME"; })" || exit 1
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
