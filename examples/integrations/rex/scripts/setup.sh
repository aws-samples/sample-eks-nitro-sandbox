#!/usr/bin/env bash
# Create everything the blueprint needs and start the developer's pod. Safe to run again: each resource
# is reused only when it carries the ManagedBy=rex mark, and the script stops with a message when
# something with the same name is not the blueprint's. Publishes nothing: sshd and the AI gateway are
# ClusterIP Services.
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/common.sh"
source "$(dirname "${BASH_SOURCE[0]}")/s3files.sh"
source "$(dirname "${BASH_SOURCE[0]}")/websearch.sh"
load_env

say "1/6 checks"
require_helm4
preflight
require_docker
require_runtimeclass
check_agent_sandbox
check_gateway_installs
s3f_check_driver
[[ -s "$SSH_PUBLIC_KEY_FILE" ]] || die "no SSH public key at $SSH_PUBLIC_KEY_FILE; set SSH_PUBLIC_KEY_FILE in .env"
grep -qE '^(ssh-ed25519|ecdsa-sha2-|ssh-rsa|sk-)' "$SSH_PUBLIC_KEY_FILE" ||
  die "$SSH_PUBLIC_KEY_FILE does not look like an SSH public key"   # the chart's schema checks every line again

say "2/6 namespace"
label="$(ns_label "$NAMESPACE")"
if [[ "$label" == ABSENT ]]; then
  render "$SAMPLE_DIR/deploy/namespace.yaml" | kc create -f -
else
  require_mark "namespace $NAMESPACE" "$label"
  echo "  reusing namespace $NAMESPACE"
fi
echo "  the StorageClass of the pod's /cache and /var/lib/docker volumes:"
choose_storage_class

say "3/6 the workspace on S3 Files"
s3f_up
s3f_developer
state_put "S3F_AP_$DEVELOPER" "$S3F_AP_ID"

say "4/6 the image"
bash "$SAMPLE_DIR/scripts/build-image.sh" | tee "$TMP_DIR/build-image.out"
IMAGE="$(sed -n 's/^IMAGE=//p' "$TMP_DIR/build-image.out" | tail -1)"
[[ -n "$IMAGE" ]] || die "build-image.sh printed no image"

say "5/6 the AI gateway, and its Bedrock role through EKS Pod Identity"
# The name table as the cluster would store it (a server-side dry run, which changes nothing) is what
# the role's policy is written from, before the role or the gateway change; the same rendered file
# is applied below.
hm template "$PLATFORM_RELEASE" "$PLATFORM_CHART" --set region="$AWS_REGION" --show-only templates/models.yaml >"$TMP_DIR/models.rendered.yaml" ||
  die "the rex-platform chart did not render its model names (above)"
# The model names are Helm's after the first run: kubectl warns about the missing last-applied annotation
# for each, which says nothing about this check, so that warning is dropped and any other line is shown.
kc -n "$NAMESPACE" apply --dry-run=server -f "$TMP_DIR/models.rendered.yaml" -o json >"$TMP_DIR/models.dry-run.json" 2>"$TMP_DIR/dry-run.err" ||
  { cat "$TMP_DIR/dry-run.err" >&2; die "the cluster refused the rex-platform model names in a dry run (above); the role and the gateway are unchanged"; }
grep -v 'last-applied-configuration' "$TMP_DIR/dry-run.err" >&2 || true
gateway_policy "$TMP_DIR/models.dry-run.json" >"$TMP_DIR/bedrock-role-policy.json"
models_ok "$TMP_DIR/models.dry-run.json"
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
    aws eks create-pod-identity-association --cluster-name "$CLUSTER_NAME" --namespace "$NAMESPACE" \
      --service-account "$GATEWAY" --role-arn "arn:aws:iam::$ACCOUNT_ID:role/$ROLE_NAME" \
      --tags ManagedBy="$SAMPLE",auto-delete=no >/dev/null 2>"$TMP_DIR/assoc.err" || rc=$?
    [[ $rc == 0 ]] && break
    grep -q 'Cross-account pass role is not allowed' "$TMP_DIR/assoc.err" && [[ $try -lt 7 ]] ||
      { cat "$TMP_DIR/assoc.err" >&2; die "could not associate $NAMESPACE/$GATEWAY with role $ROLE_NAME"; }
    echo "  IAM does not have role $ROLE_NAME everywhere yet; trying again in 10 s"
    sleep 10
  done
  echo "  associated service account $NAMESPACE/$GATEWAY with role $ROLE_NAME"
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
# Web search: the AgentCore gateway and its roles, and the search proxy's association, before the proxy pod exists.
ws_up
# The platform release: the developers' service account, the gateway and its model names. The
# association exists before the proxy pod starts, so the pod gets the role's credentials from its first
# start. Helm removes a model name that has left the chart's values.
hm_install "$PLATFORM_RELEASE" "$PLATFORM_CHART" --set region="$AWS_REGION" ${WS_HELM_ARGS[@]+"${WS_HELM_ARGS[@]}"} --wait --timeout 10m >"$TMP_DIR/platform-install.out" ||
  die "helm could not install $PLATFORM_RELEASE (see $TMP_DIR/platform-install.out)"
kc -n "$NAMESPACE" wait "gateway/$GATEWAY" --for=condition=Programmed --timeout=300s >/dev/null ||
  die "gateway $GATEWAY is not Programmed after 5 minutes: kubectl -n $NAMESPACE describe gateway $GATEWAY"
kc -n "$NAMESPACE" rollout status "deployment/$GATEWAY" --timeout=300s >/dev/null ||
  die "the gateway's proxy is not ready after 5 minutes"
svc_type="$(kc -n "$NAMESPACE" get service "$GATEWAY" -o jsonpath='{.spec.type}')" ||
  die "could not read the gateway's Service"
[[ "$svc_type" == ClusterIP ]] || die "the gateway's Service is $svc_type, not ClusterIP; check the rex-platform chart"
if [[ "$WEB_SEARCH" == on ]]; then
  kc -n "$NAMESPACE" wait gateway/rex-search --for=condition=Programmed --timeout=300s >/dev/null ||
    die "gateway rex-search is not Programmed after 5 minutes: kubectl -n $NAMESPACE describe gateway rex-search"
  kc -n "$NAMESPACE" rollout status deployment/rex-search --timeout=300s >/dev/null || die "the search proxy is not ready after 5 minutes"
  if [[ "$WS_RESTART" == 1 ]]; then
    kc -n "$NAMESPACE" rollout restart deployment/rex-search >/dev/null && kc -n "$NAMESPACE" rollout status deployment/rex-search --timeout=300s >/dev/null ||
      die "could not restart the search proxy, which was running before its Pod Identity association"
    echo "  restarted the search proxy: it was running before its Pod Identity association"
  fi
  svc_type="$(kc -n "$NAMESPACE" get service rex-search -o jsonpath='{.spec.type}')" || die "could not read the search proxy's Service"
  [[ "$svc_type" == ClusterIP ]] || die "the search proxy's Service is $svc_type, not ClusterIP; check the rex-platform chart"
  echo "  search proxy rex-search is Programmed; Service rex-search is ClusterIP"
fi
echo "  release $PLATFORM_RELEASE deployed; gateway $GATEWAY is Programmed; Service $GATEWAY is ClusterIP; $(grep -c '^kind: AgentgatewayModel' "$TMP_DIR/models.rendered.yaml") model names"

say "6/6 the developer's release"
IMAGE="$IMAGE" bash "$SAMPLE_DIR/scripts/start.sh"
