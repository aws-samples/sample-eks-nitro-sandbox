#!/usr/bin/env bash
# Create everything the sample needs, and start the pod. Safe to run again: each resource
# is reused only when it carries the ManagedBy=strands-stash mark, and the script stops
# with a message when something with the same name is not the sample's.
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/common.sh"
source "$(dirname "${BASH_SOURCE[0]}")/knowledge-base.sh"
source "$(dirname "${BASH_SOURCE[0]}")/s3files.sh"
load_env

say "1/9 checks"
preflight
s3f_check_driver

say "2/9 namespace and durable storage"
label="$(ns_label "$NAMESPACE")"
if [[ "$label" == ABSENT ]]; then
  render "$SAMPLE_DIR/deploy/namespace.yaml" | kc create -f -
else
  require_mark "namespace $NAMESPACE" "$label"
  echo "  reusing namespace $NAMESPACE"
fi
s3f_up
s3f_session session-a

say "3/9 image"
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

say "4/9 AgentCore Memory, two of them"
ensure_memory "$MEMORY_NAME" '[
  {"semanticMemoryStrategy": {"name": "facts", "namespaces": ["/actor/{actorId}/facts/"]}},
  {"summaryMemoryStrategy": {"name": "summaries", "namespaces": ["/actor/{actorId}/summaries/{sessionId}/"]}}]'
MEMORY_ID="$MEM_ID"; MEMORY_ARN="$MEM_ARN"
ensure_memory "$TEAM_MEMORY_NAME" '[{"semanticMemoryStrategy": {"name": "facts", "namespaces": ["/team/facts/"]}}]'
TEAM_MEMORY_ARN="$MEM_ARN"
export MEMORY_ARN TEAM_MEMORY_ARN
state_put MEMORY_ARN "$MEMORY_ARN"

say "5/9 knowledge base over the runbooks"
create_kb
echo "  knowledge base $KB_ID is ready, in bucket $KB_BUCKET"

say "6/9 AgentCore Gateway with a web-search and a knowledge-base target"
# The Gateway's own role is separate from the pod's role. It lets the Gateway call the AWS web search tool.
if aws_exists NoSuchEntity iam get-role --role-name "$GATEWAY_ROLE_NAME" --output json >"$TMP_DIR/gwrole.json"; then
  require_mark "role $GATEWAY_ROLE_NAME" "$(jq -r '.Role.Tags[]? | select(.Key=="ManagedBy") | .Value' "$TMP_DIR/gwrole.json")"
else
  render "$SAMPLE_DIR/deploy/gateway-trust.json" >"$TMP_DIR/gateway-trust.json"
  aws iam create-role --role-name "$GATEWAY_ROLE_NAME" --assume-role-policy-document "file://$TMP_DIR/gateway-trust.json" \
    --tags Key=ManagedBy,Value="$SAMPLE" Key=auto-delete,Value=no >/dev/null
  sleep 15   # a new role takes a few seconds to be usable by the Gateway service
fi
render "$SAMPLE_DIR/deploy/gateway-role-policy.json" >"$TMP_DIR/gateway-role-policy.json"
aws iam put-role-policy --role-name "$GATEWAY_ROLE_NAME" --policy-name strands-stash-gateway \
  --policy-document "file://$TMP_DIR/gateway-role-policy.json"
GATEWAY_ID="$(aws bedrock-agentcore-control list-gateways --query "items[?name=='$GATEWAY_NAME'].gatewayId | [0]" --output text)" ||
  die "could not list the Gateways"
if [[ "$GATEWAY_ID" == None ]]; then
  GATEWAY_ID="$(aws bedrock-agentcore-control create-gateway --name "$GATEWAY_NAME" --protocol-type MCP \
    --authorizer-type AWS_IAM --role-arn "arn:aws:iam::$ACCOUNT_ID:role/$GATEWAY_ROLE_NAME" \
    --tags ManagedBy="$SAMPLE",auto-delete=no --query gatewayId --output text)"
fi
for _ in $(seq 1 30); do
  status="$(aws bedrock-agentcore-control get-gateway --gateway-identifier "$GATEWAY_ID" --query status --output text)"
  [[ "$status" == READY ]] && break
  [[ "$status" == FAILED ]] && die "Gateway $GATEWAY_ID failed"
  sleep 5
done
[[ "$status" == READY ]] || die "Gateway $GATEWAY_ID is $status after 150 seconds"
GATEWAY_ARN="$(aws bedrock-agentcore-control get-gateway --gateway-identifier "$GATEWAY_ID" --query gatewayArn --output text)"
GATEWAY_URL="$(aws bedrock-agentcore-control get-gateway --gateway-identifier "$GATEWAY_ID" --query gatewayUrl --output text)"
gw_mark="$(aws bedrock-agentcore-control list-tags-for-resource --resource-arn "$GATEWAY_ARN" --query 'tags.ManagedBy' --output text)" ||
  die "could not read the tags of Gateway $GATEWAY_ID"
require_mark "Gateway $GATEWAY_ID" "$gw_mark"
# ensure_target <name> <target configuration>: creates a connector target unless it exists, and waits for READY.
ensure_target() {
  local name="$1" config="$2" id
  id="$(aws bedrock-agentcore-control list-gateway-targets --gateway-identifier "$GATEWAY_ID" \
    --query "items[?name=='$name'].targetId | [0]" --output text)" || die "could not list the Gateway targets"
  if [[ "$id" == None ]]; then
    id="$(aws bedrock-agentcore-control create-gateway-target --gateway-identifier "$GATEWAY_ID" --name "$name" \
      --target-configuration "$config" \
      --credential-provider-configurations '[{"credentialProviderType":"GATEWAY_IAM_ROLE"}]' --query targetId --output text)"
  fi
  for _ in $(seq 1 30); do
    status="$(aws bedrock-agentcore-control get-gateway-target --gateway-identifier "$GATEWAY_ID" --target-id "$id" --query status --output text)"
    [[ "$status" == READY ]] && return 0
    [[ "$status" == FAILED ]] && die "the $name target failed"
    sleep 5
  done
  die "the $name target is $status after 150 seconds"
}
# The connector's configuration name is the tool name with its exact case: WebSearch, Retrieve.
ensure_target web-search '{"mcp":{"connector":{"source":{"connectorId":"web-search"},"configurations":[{"name":"WebSearch","parameterValues":{}}]}}}'
ensure_target managed-kb '{"mcp":{"connector":{"source":{"connectorId":"bedrock-knowledge-bases"},"configurations":[{"name":"Retrieve","parameterValues":{"knowledgeBaseId":"'"$KB_ID"'","retrievalConfiguration":{"managedSearchConfiguration":{"numberOfResults":5}}}}]}}}'
export GATEWAY_ARN GATEWAY_URL
state_put GATEWAY_ID "$GATEWAY_ID"
echo "  Gateway $GATEWAY_ID is READY with the targets web-search and managed-kb"

say "7/9 the role, and Pod Identity"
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

say "8/9 the Stash configs, and the token for the remote source"
mkdir -p "$TMP_DIR/configs"
for name in ops bench cache web limits remote broken team harness; do render "$SAMPLE_DIR/deploy/$name.toml" >"$TMP_DIR/configs/$name.toml"; done
kc -n "$NAMESPACE" create configmap stash-configs --from-file="$TMP_DIR/configs" \
  --dry-run=client -o yaml | kc -n "$NAMESPACE" apply -f - >/dev/null
# The bearer token of the remote MCP source: random, kept in a file, never on a command line.
if ! kc_present secret faq-token -n "$NAMESPACE"; then
  trap 'rm -f "$TMP_DIR/faq-token"' EXIT
  (umask 077; head -c 24 /dev/urandom | base64 >"$TMP_DIR/faq-token")
  kc -n "$NAMESPACE" create secret generic faq-token --from-file=token="$TMP_DIR/faq-token" >/dev/null
  rm -f "$TMP_DIR/faq-token"
fi

say "9/9 the pod, and a check of the tags"
repo_arn="$(aws ecr describe-repositories --repository-names "$REPOSITORY" --query 'repositories[0].repositoryArn' --output text)"
need_tags "ECR repository" "$(aws ecr list-tags-for-resource --resource-arn "$repo_arn" --query "tags[?Key=='ManagedBy'].Value | [0]" --output text)" \
  "$(aws ecr list-tags-for-resource --resource-arn "$repo_arn" --query "tags[?Key=='auto-delete'].Value | [0]" --output text)"
need_tags "IAM role" "$(aws iam list-role-tags --role-name "$ROLE_NAME" --query "Tags[?Key=='ManagedBy'].Value | [0]" --output text)" \
  "$(aws iam list-role-tags --role-name "$ROLE_NAME" --query "Tags[?Key=='auto-delete'].Value | [0]" --output text)"
need_tags "AgentCore memory" "$(aws bedrock-agentcore-control list-tags-for-resource --resource-arn "$MEMORY_ARN" --query 'tags.ManagedBy' --output text)" \
  "$(aws bedrock-agentcore-control list-tags-for-resource --resource-arn "$MEMORY_ARN" --query 'tags."auto-delete"' --output text)"
need_tags "AgentCore team memory" "$(aws bedrock-agentcore-control list-tags-for-resource --resource-arn "$TEAM_MEMORY_ARN" --query 'tags.ManagedBy' --output text)" \
  "$(aws bedrock-agentcore-control list-tags-for-resource --resource-arn "$TEAM_MEMORY_ARN" --query 'tags."auto-delete"' --output text)"
need_tags "Knowledge base" "$(aws bedrock-agent list-tags-for-resource --resource-arn "$KB_ARN" --query 'tags.ManagedBy' --output text)" \
  "$(aws bedrock-agent list-tags-for-resource --resource-arn "$KB_ARN" --query 'tags."auto-delete"' --output text)"
need_tags "Knowledge base role" "$(aws iam list-role-tags --role-name "$KB_ROLE_NAME" --query "Tags[?Key=='ManagedBy'].Value | [0]" --output text)" \
  "$(aws iam list-role-tags --role-name "$KB_ROLE_NAME" --query "Tags[?Key=='auto-delete'].Value | [0]" --output text)"
need_tags "Knowledge base bucket" "$(aws s3api get-bucket-tagging --bucket "$KB_BUCKET" --query "TagSet[?Key=='ManagedBy'].Value | [0]" --output text)" \
  "$(aws s3api get-bucket-tagging --bucket "$KB_BUCKET" --query "TagSet[?Key=='auto-delete'].Value | [0]" --output text)"
need_tags "Gateway role" "$(aws iam list-role-tags --role-name "$GATEWAY_ROLE_NAME" --query "Tags[?Key=='ManagedBy'].Value | [0]" --output text)" \
  "$(aws iam list-role-tags --role-name "$GATEWAY_ROLE_NAME" --query "Tags[?Key=='auto-delete'].Value | [0]" --output text)"
need_tags "AgentCore Gateway" "$(aws bedrock-agentcore-control list-tags-for-resource --resource-arn "$GATEWAY_ARN" --query 'tags.ManagedBy' --output text)" \
  "$(aws bedrock-agentcore-control list-tags-for-resource --resource-arn "$GATEWAY_ARN" --query 'tags."auto-delete"' --output text)"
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
