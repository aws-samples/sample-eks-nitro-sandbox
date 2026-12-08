#!/usr/bin/env bash
# Create everything the sample needs, and start the pod. Safe to run again: each resource
# is reused only when it carries the ManagedBy=strands-stash mark, and the script stops
# with a message when something with the same name is not the sample's.
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/common.sh"
load_env

say "1/7 checks"
preflight

say "2/7 namespace"
label="$(ns_label "$NAMESPACE")"
if [[ "$label" == ABSENT ]]; then
  render "$SAMPLE_DIR/deploy/namespace.yaml" | kc create -f -
else
  require_mark "namespace $NAMESPACE" "$label"
  echo "  reusing namespace $NAMESPACE"
fi

say "3/7 image"
REGISTRY="$ACCOUNT_ID.dkr.ecr.$AWS_REGION.amazonaws.com"
if aws_exists RepositoryNotFoundException ecr describe-repositories --repository-names "$REPOSITORY" \
    --output json >"$TMP_DIR/repo.json"; then
  arn="$(jq -r '.repositories[0].repositoryArn' "$TMP_DIR/repo.json")"
  require_mark "ECR repository $REPOSITORY" "$(aws ecr list-tags-for-resource --resource-arn "$arn" \
    --query "tags[?Key=='ManagedBy'].Value | [0]" --output text)"
else
  aws ecr create-repository --repository-name "$REPOSITORY" --image-scanning-configuration scanOnPush=true \
    --tags Key=ManagedBy,Value="$SAMPLE" Key=auto-delete,Value=no >/dev/null
fi
TAG="$(cd "$SAMPLE_DIR" && find Dockerfile requirements.txt src runbooks -type f ! -name '*.pyc' -print0 |
  sort -z | xargs -0 sha256sum | sha256sum | cut -c1-16)"
IMAGE="$REGISTRY/$REPOSITORY:$TAG"
if aws_exists ImageNotFoundException ecr describe-images --repository-name "$REPOSITORY" \
    --image-ids imageTag="$TAG" >/dev/null; then
  echo "  reusing $IMAGE"
else
  docker_config="$(mktemp -d "$TMP_DIR/docker.XXXXXX")"
  (
    trap 'printf "{}\n" > "$docker_config/config.json"' EXIT
    aws ecr get-login-password | docker --config "$docker_config" login --username AWS \
      --password-stdin "$REGISTRY" >/dev/null
    DOCKER_BUILDKIT=1 docker --config "$docker_config" build --platform linux/amd64 \
      -t "$IMAGE" "$SAMPLE_DIR"
    docker --config "$docker_config" push "$IMAGE" >/dev/null
  ) || die "the image build or push failed"
  echo "  pushed $IMAGE"
fi

say "4/7 AgentCore Memory"
MEMORY_ID=""
ids="$(memory_ids)"
for id in $ids; do MEMORY_ID="$id"; done
if [[ -n "$MEMORY_ID" ]]; then
  MEMORY_ARN="$(aws bedrock-agentcore-control get-memory --memory-id "$MEMORY_ID" --query memory.arn --output text)"
  require_mark "memory $MEMORY_ID" "$(aws bedrock-agentcore-control list-tags-for-resource \
    --resource-arn "$MEMORY_ARN" --query 'tags.ManagedBy' --output text)"
else
  MEMORY_ID="$(aws bedrock-agentcore-control create-memory --name "$MEMORY_NAME" \
    --event-expiry-duration 7 --tags ManagedBy=$SAMPLE,auto-delete=no \
    --memory-strategies '[
      {"semanticMemoryStrategy": {"name": "facts", "namespaces": ["/actor/{actorId}/facts/"]}},
      {"summaryMemoryStrategy": {"name": "summaries", "namespaces": ["/actor/{actorId}/summaries/{sessionId}/"]}}]' \
    --query memory.id --output text)"
  MEMORY_ARN="$(aws bedrock-agentcore-control get-memory --memory-id "$MEMORY_ID" --query memory.arn --output text)"
fi
for _ in $(seq 1 60); do
  status="$(aws bedrock-agentcore-control get-memory --memory-id "$MEMORY_ID" --query memory.status --output text)"
  [[ "$status" == ACTIVE ]] && break
  [[ "$status" == FAILED ]] && die "memory $MEMORY_ID failed"
  sleep 10
done
[[ "$status" == ACTIVE ]] || die "memory $MEMORY_ID is $status after 10 minutes"
export MEMORY_ARN
state_put MEMORY_ARN "$MEMORY_ARN"
echo "  memory $MEMORY_ID is ACTIVE"

say "5/7 the role, and Pod Identity"
if aws_exists NoSuchEntity iam get-role --role-name "$ROLE_NAME" --output json >"$TMP_DIR/role.json"; then
  require_mark "role $ROLE_NAME" "$(jq -r '.Role.Tags[]? | select(.Key=="ManagedBy") | .Value' "$TMP_DIR/role.json")"
else
  aws iam create-role --role-name "$ROLE_NAME" \
    --assume-role-policy-document "file://$SAMPLE_DIR/deploy/pod-identity-trust.json" \
    --tags Key=ManagedBy,Value="$SAMPLE" Key=auto-delete,Value=no >/dev/null
fi
render "$SAMPLE_DIR/deploy/role-policy.json" >"$TMP_DIR/role-policy.json"
aws iam put-role-policy --role-name "$ROLE_NAME" --policy-name strands-stash \
  --policy-document "file://$TMP_DIR/role-policy.json"
aws iam update-assume-role-policy --role-name "$ROLE_NAME" \
  --policy-document "file://$SAMPLE_DIR/deploy/pod-identity-trust.json"
render "$SAMPLE_DIR/deploy/service-account.yaml" | kc apply -f - >/dev/null
associations="$(aws eks list-pod-identity-associations --cluster-name "$CLUSTER_NAME" --namespace "$NAMESPACE" \
  --service-account strands-stash --query 'associations[].associationId' --output text)"
if [[ -z "$associations" ]]; then
  aws eks create-pod-identity-association --cluster-name "$CLUSTER_NAME" --namespace "$NAMESPACE" \
    --service-account strands-stash --role-arn "arn:aws:iam::$ACCOUNT_ID:role/$ROLE_NAME" \
    --tags ManagedBy=$SAMPLE,auto-delete=no --query association.associationId --output text
else
  for id in $associations; do
    assoc="$(aws eks describe-pod-identity-association --cluster-name "$CLUSTER_NAME" --association-id "$id" \
      --query 'association.[tags.ManagedBy, roleArn]' --output text)"
    [[ "$assoc" == "$SAMPLE"$'\t'"arn:aws:iam::$ACCOUNT_ID:role/$ROLE_NAME" ]] ||
      die "association $id is not this sample's (ManagedBy and role are '$assoc'); not reusing it"
  done
  echo "  reusing association $associations"
fi

say "6/7 the Stash configs"
mkdir -p "$TMP_DIR/configs"
for name in ops bench cache; do render "$SAMPLE_DIR/deploy/$name.toml" >"$TMP_DIR/configs/$name.toml"; done
kc -n "$NAMESPACE" create configmap stash-configs --from-file="$TMP_DIR/configs" \
  --dry-run=client -o yaml | kc -n "$NAMESPACE" apply -f - >/dev/null

say "7/7 the pod, and a check of the tags"
repo_arn="$(aws ecr describe-repositories --repository-names "$REPOSITORY" --query 'repositories[0].repositoryArn' --output text)"
need_tags "ECR repository" "$(aws ecr list-tags-for-resource --resource-arn "$repo_arn" --query "tags[?Key=='ManagedBy'].Value | [0]" --output text)" \
  "$(aws ecr list-tags-for-resource --resource-arn "$repo_arn" --query "tags[?Key=='auto-delete'].Value | [0]" --output text)"
need_tags "IAM role" "$(aws iam list-role-tags --role-name "$ROLE_NAME" --query "Tags[?Key=='ManagedBy'].Value | [0]" --output text)" \
  "$(aws iam list-role-tags --role-name "$ROLE_NAME" --query "Tags[?Key=='auto-delete'].Value | [0]" --output text)"
need_tags "AgentCore memory" "$(aws bedrock-agentcore-control list-tags-for-resource --resource-arn "$MEMORY_ARN" --query 'tags.ManagedBy' --output text)" \
  "$(aws bedrock-agentcore-control list-tags-for-resource --resource-arn "$MEMORY_ARN" --query 'tags."auto-delete"' --output text)"
ids="$(aws eks list-pod-identity-associations --cluster-name "$CLUSTER_NAME" --namespace "$NAMESPACE" \
  --service-account strands-stash --query 'associations[].associationId' --output text)"
[[ -n "$ids" ]] || die "the Pod Identity association is missing"
for id in $ids; do
  need_tags "Pod Identity association $id" \
    "$(aws eks describe-pod-identity-association --cluster-name "$CLUSTER_NAME" --association-id "$id" --query 'association.tags.ManagedBy' --output text)" \
    "$(aws eks describe-pod-identity-association --cluster-name "$CLUSTER_NAME" --association-id "$id" --query 'association.tags."auto-delete"' --output text)"
done
if ! kc_present pod strands-stash -n "$NAMESPACE"; then
  render "$SAMPLE_DIR/deploy/pod.yaml" | kc create -f -
fi
kc -n "$NAMESPACE" wait pod/strands-stash --for=condition=Ready --timeout=600s
state_put IMAGE "$IMAGE"
echo "done: kubectl --context $KUBE_CONTEXT -n $NAMESPACE exec strands-stash -- stash status"
