#!/usr/bin/env bash
# Create everything the blueprint needs and start the developer's pod. Safe to run again: each resource
# is reused only when it carries the ManagedBy=rex mark, and the script stops with a message when
# something with the same name is not the blueprint's. Publishes nothing: sshd and the AI gateway are
# ClusterIP Services.
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/common.sh"
source "$(dirname "${BASH_SOURCE[0]}")/s3files.sh"
load_env

say "1/7 checks"
preflight
require_docker
require_runtimeclass
check_agent_sandbox
check_gateway_installs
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

say "5/7 the AI gateway, and its Bedrock role through EKS Pod Identity"
# The name table as the cluster would store it (a server-side dry run, which changes nothing) is what
# the role's policy is written from, before the role or the gateway change; the same rendered file
# is applied below.
render "$SAMPLE_DIR/deploy/models.yaml" >"$TMP_DIR/models.rendered.yaml"
kc apply --dry-run=server -f "$TMP_DIR/models.rendered.yaml" -o json >"$TMP_DIR/models.dry-run.json" ||
  die "the cluster refused deploy/models.yaml in a dry run (above); the role and the gateway are unchanged"
gateway_policy "$TMP_DIR/models.dry-run.json" >"$TMP_DIR/bedrock-role-policy.json"
models_ok "$TMP_DIR/models.dry-run.json"
# Objects already attached to the blueprint's gateway must all be the blueprint's.
gateway_models "$TMP_DIR/models.existing.json"
foreign="$(jq -r --arg mark "$SAMPLE" '.items[] | select((.metadata.labels["app.kubernetes.io/managed-by"] // "") != $mark) | .metadata.name' "$TMP_DIR/models.existing.json")"
[[ -z "$foreign" ]] || die "AgentgatewayModel(s) attached to Gateway $GATEWAY that are not this blueprint's: $(tr '\n' ' ' <<<"$foreign")"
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
aws iam put-role-policy --role-name "$ROLE_NAME" --policy-name bedrock-invoke \
  --policy-document "file://$TMP_DIR/bedrock-role-policy.json"
kc_present serviceaccount rex -n "$NAMESPACE" || render "$SAMPLE_DIR/deploy/service-account.yaml" | kc create -f -
# The developer's pod has no AWS role. An association that an earlier version of this blueprint gave
# its service account is removed, when it is the blueprint's; anything else stops setup.
assoc="$(aws eks list-pod-identity-associations --cluster-name "$CLUSTER_NAME" --namespace "$NAMESPACE" \
  --service-account rex --query 'associations[].associationId' --output text)" ||
  die "could not list the Pod Identity associations of $NAMESPACE/rex"
for a in $assoc; do
  found="$(aws eks describe-pod-identity-association --cluster-name "$CLUSTER_NAME" --association-id "$a" \
    --query '[association.roleArn, association.tags.ManagedBy]' --output text)" ||
    die "could not read the Pod Identity association $a"
  read -r arn mark <<<"$found"
  [[ "$mark" == "$SAMPLE" && "$arn" == "arn:aws:iam::$ACCOUNT_ID:role/$ROLE_NAME" ]] ||
    die "service account $NAMESPACE/rex has Pod Identity association $a ($arn) that is not the blueprint's; the developer's pod must have no AWS role"
  aws eks delete-pod-identity-association --cluster-name "$CLUSTER_NAME" --association-id "$a" >/dev/null
  echo "  removed Pod Identity association $a from $NAMESPACE/rex: the developer's pod has no AWS role"
done
# The role goes to the gateway proxy's service account, which the controller creates with the Gateway.
assoc="$(aws eks list-pod-identity-associations --cluster-name "$CLUSTER_NAME" --namespace "$NAMESPACE" \
  --service-account "$GATEWAY" --query 'associations[0].associationId' --output text)" ||
  die "could not list the Pod Identity associations of $NAMESPACE/$GATEWAY"
if [[ "$assoc" == None ]]; then
  # Right after create-role, EKS can answer "Cross-account pass role is not allowed" until IAM has the
  # new role everywhere; that answer alone is retried, for up to a minute.
  for try in 1 2 3 4 5 6 7; do
    rc=0
    assoc="$(aws eks create-pod-identity-association --cluster-name "$CLUSTER_NAME" --namespace "$NAMESPACE" \
      --service-account "$GATEWAY" --role-arn "arn:aws:iam::$ACCOUNT_ID:role/$ROLE_NAME" \
      --tags ManagedBy="$SAMPLE",auto-delete=no --query association.associationId --output text 2>"$TMP_DIR/assoc.err")" || rc=$?
    [[ $rc == 0 ]] && break
    grep -q 'Cross-account pass role is not allowed' "$TMP_DIR/assoc.err" && [[ $try -lt 7 ]] ||
      { cat "$TMP_DIR/assoc.err" >&2; die "could not associate $NAMESPACE/$GATEWAY with role $ROLE_NAME"; }
    echo "  IAM does not have role $ROLE_NAME everywhere yet; trying again in 10 s"
    sleep 10
  done
  # The association is read back: it must be the one for this service account, role and mark.
  [[ "$assoc" =~ ^a-[a-z0-9]+$ ]] || die "create-pod-identity-association returned no association id ('$assoc')"
  found="$(aws eks describe-pod-identity-association --cluster-name "$CLUSTER_NAME" --association-id "$assoc" \
    --query '[association.namespace, association.serviceAccount, association.roleArn, association.tags.ManagedBy]' --output text)" ||
    die "could not read the Pod Identity association $assoc"
  [[ "$found" == "$NAMESPACE"$'\t'"$GATEWAY"$'\t'"arn:aws:iam::$ACCOUNT_ID:role/$ROLE_NAME"$'\t'"$SAMPLE" ]] ||
    die "Pod Identity association $assoc reads back as '$found', not $NAMESPACE/$GATEWAY with role $ROLE_NAME marked $SAMPLE"
  echo "  associated service account $NAMESPACE/$GATEWAY with role $ROLE_NAME ($assoc)"
else
  found="$(aws eks describe-pod-identity-association --cluster-name "$CLUSTER_NAME" --association-id "$assoc" \
    --query '[association.roleArn, association.tags.ManagedBy]' --output text)" ||
    die "could not read the Pod Identity association $assoc"
  read -r arn mark <<<"$found"
  require_mark "Pod Identity association $assoc" "$mark"
  [[ "$arn" == "arn:aws:iam::$ACCOUNT_ID:role/$ROLE_NAME" ]] ||
    die "service account $NAMESPACE/$GATEWAY is associated with $arn, not role $ROLE_NAME"
  echo "  reusing the Pod Identity association $assoc"
fi
# The gateway and its model names. The association exists before the proxy pod starts, so the pod gets
# the role's credentials from its first start.
render "$SAMPLE_DIR/deploy/gateway.yaml" | kc apply -f -
kc apply -f "$TMP_DIR/models.rendered.yaml" >"$TMP_DIR/models-apply.out"
# A name taken out of deploy/models.yaml goes from the gateway too.
wanted="$(sed -n 's|^agentgatewaymodel\.agentgateway\.dev/\([^ ]*\) .*|\1|p' "$TMP_DIR/models-apply.out")"
[[ -n "$wanted" ]] || die "kubectl apply of deploy/models.yaml printed no model names"
have="$(kc -n "$NAMESPACE" get agentgatewaymodels -l app.kubernetes.io/managed-by="$SAMPLE" -o name)" ||
  die "could not list the gateway's model names"
for m in $have; do
  grep -qxF "${m#*/}" <<<"$wanted" && continue
  kc -n "$NAMESPACE" delete "$m" >/dev/null
  echo "  removed model name ${m#*/}, which deploy/models.yaml no longer has"
done
kc -n "$NAMESPACE" wait "gateway/$GATEWAY" --for=condition=Programmed --timeout=300s >/dev/null ||
  die "gateway $GATEWAY is not Programmed after 5 minutes: kubectl -n $NAMESPACE describe gateway $GATEWAY"
kc -n "$NAMESPACE" rollout status "deployment/$GATEWAY" --timeout=300s >/dev/null ||
  die "the gateway's proxy is not ready after 5 minutes"
svc_type="$(kc -n "$NAMESPACE" get service "$GATEWAY" -o jsonpath='{.spec.type}')" ||
  die "could not read the gateway's Service"
[[ "$svc_type" == ClusterIP ]] || die "the gateway's Service is $svc_type, not ClusterIP; check deploy/gateway.yaml"
echo "  gateway $GATEWAY is Programmed; Service $GATEWAY is ClusterIP; $(grep -c '^kind: AgentgatewayModel' "$SAMPLE_DIR/deploy/models.yaml") model names"

say "6/7 SSH: the developer's key, and sshd inside the cluster only"
# The ConfigMap always holds the key file named in .env, so a changed file replaces the old key.
kc -n "$NAMESPACE" create configmap "$SANDBOX-ssh-keys" --from-file=authorized_keys="$SSH_PUBLIC_KEY_FILE" \
  --dry-run=client -o yaml | kc apply -f -
kc_present service "$SANDBOX-ssh" -n "$NAMESPACE" || render "$SAMPLE_DIR/deploy/ssh-service.yaml" | kc create -f -

say "7/7 the developer's pod"
IMAGE="$IMAGE" bash "$SAMPLE_DIR/scripts/start.sh"
