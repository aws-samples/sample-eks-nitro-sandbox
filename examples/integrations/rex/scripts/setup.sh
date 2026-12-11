#!/usr/bin/env bash
# Create everything the blueprint needs and start the developer's pod. Safe to run again: each resource
# is reused only when it carries the ManagedBy=rex mark, and the script stops with a message when
# something with the same name is not the blueprint's. Publishes nothing: sshd is a ClusterIP Service.
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/common.sh"
source "$(dirname "${BASH_SOURCE[0]}")/s3files.sh"
load_env

say "1/7 checks"
preflight
require_docker
require_runtimeclass
check_agent_sandbox
s3f_check_driver
[[ -s "$SSH_PUBLIC_KEY_FILE" ]] || die "no SSH public key at $SSH_PUBLIC_KEY_FILE; set SSH_PUBLIC_KEY_FILE in .env"
grep -qE '^(ssh-ed25519|ecdsa-sha2-|ssh-rsa|sk-)' "$SSH_PUBLIC_KEY_FILE" ||
  die "$SSH_PUBLIC_KEY_FILE does not look like an SSH public key"

say "2/7 namespace"
label="$(ns_label "$NAMESPACE")"
if [[ "$label" == ABSENT ]]; then
  render "$SAMPLE_DIR/deploy/namespace.yaml" | kc create -f -
else
  require_mark "namespace $NAMESPACE" "$label"
  echo "  reusing namespace $NAMESPACE"
fi

say "3/7 the workspace on S3 Files"
s3f_up
s3f_developer
state_put S3F_AP_ID "$S3F_AP_ID"

say "4/7 the image"
bash "$SAMPLE_DIR/scripts/build-image.sh" | tee "$TMP_DIR/build-image.out"
IMAGE="$(sed -n 's/^IMAGE=//p' "$TMP_DIR/build-image.out" | tail -1)"
[[ -n "$IMAGE" ]] || die "build-image.sh printed no image"

say "5/7 the Bedrock role, through EKS Pod Identity"
if aws_exists NoSuchEntity iam get-role --role-name "$ROLE_NAME" --output json >"$TMP_DIR/role.json"; then
  require_mark "role $ROLE_NAME" "$(jq -r '.Role.Tags[]? | select(.Key=="ManagedBy") | .Value' "$TMP_DIR/role.json")"
  # A reused role gets this blueprint's trust policy back, and may hold nothing but its own policy.
  attached="$(aws iam list-attached-role-policies --role-name "$ROLE_NAME" --query 'AttachedPolicies[].PolicyArn' --output text)" ||
    die "could not list the policies attached to role $ROLE_NAME"
  [[ -z "$attached" ]] || die "role $ROLE_NAME has attached policies ($attached); this blueprint gives it only its own inline policy"
  inline="$(aws iam list-role-policies --role-name "$ROLE_NAME" --query 'PolicyNames' --output text)" ||
    die "could not list the inline policies of role $ROLE_NAME"
  [[ -z "$inline" || "$inline" == bedrock-invoke ]] ||
    die "role $ROLE_NAME has inline policies other than bedrock-invoke ($inline); not reusing it"
  aws iam update-assume-role-policy --role-name "$ROLE_NAME" \
    --policy-document "file://$SAMPLE_DIR/deploy/pod-identity-trust.json"
  echo "  reusing role $ROLE_NAME"
else
  aws iam create-role --role-name "$ROLE_NAME" \
    --assume-role-policy-document "file://$SAMPLE_DIR/deploy/pod-identity-trust.json" \
    --tags Key=ManagedBy,Value="$SAMPLE" Key=auto-delete,Value=no >/dev/null
  echo "  created role $ROLE_NAME"
fi
render "$SAMPLE_DIR/deploy/bedrock-role-policy.json" >"$TMP_DIR/bedrock-role-policy.json"
aws iam put-role-policy --role-name "$ROLE_NAME" --policy-name bedrock-invoke \
  --policy-document "file://$TMP_DIR/bedrock-role-policy.json"
kc_present serviceaccount rex -n "$NAMESPACE" || render "$SAMPLE_DIR/deploy/service-account.yaml" | kc create -f -
assoc="$(aws eks list-pod-identity-associations --cluster-name "$CLUSTER_NAME" --namespace "$NAMESPACE" \
  --service-account rex --query 'associations[0].associationId' --output text)" ||
  die "could not list the Pod Identity associations"
if [[ "$assoc" == None ]]; then
  aws eks create-pod-identity-association --cluster-name "$CLUSTER_NAME" --namespace "$NAMESPACE" \
    --service-account rex --role-arn "arn:aws:iam::$ACCOUNT_ID:role/$ROLE_NAME" \
    --tags ManagedBy="$SAMPLE",auto-delete=no >/dev/null
  echo "  associated service account $NAMESPACE/rex with role $ROLE_NAME"
else
  found="$(aws eks describe-pod-identity-association --cluster-name "$CLUSTER_NAME" --association-id "$assoc" \
    --query '[association.roleArn, association.tags.ManagedBy]' --output text)" ||
    die "could not read the Pod Identity association $assoc"
  read -r arn mark <<<"$found"
  require_mark "Pod Identity association $assoc" "$mark"
  [[ "$arn" == "arn:aws:iam::$ACCOUNT_ID:role/$ROLE_NAME" ]] ||
    die "service account $NAMESPACE/rex is associated with $arn, not role $ROLE_NAME"
  echo "  reusing the Pod Identity association $assoc"
fi

say "6/7 SSH: the developer's key, and sshd inside the cluster only"
# The ConfigMap always holds the key file named in .env, so a changed file replaces the old key.
kc -n "$NAMESPACE" create configmap "$SANDBOX-ssh-keys" --from-file=authorized_keys="$SSH_PUBLIC_KEY_FILE" \
  --dry-run=client -o yaml | kc apply -f -
kc_present service "$SANDBOX-ssh" -n "$NAMESPACE" || render "$SAMPLE_DIR/deploy/ssh-service.yaml" | kc create -f -

say "7/7 the developer's pod"
IMAGE="$IMAGE" bash "$SAMPLE_DIR/scripts/start.sh"
