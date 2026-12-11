#!/usr/bin/env bash
# Remove everything setup.sh and expose.sh created, the developer's files on S3 Files included. Touches
# only what carries the ManagedBy=rex mark, or lives in the namespace that carries the label. Leaves
# the shared installs (agent-sandbox, the Amazon EFS CSI driver) as they are. Exits non-zero when it
# skipped something or could not check it.
set -uo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/common.sh"
source "$(dirname "${BASH_SOURCE[0]}")/s3files.sh"
load_env
preflight || exit 1
rc=0

say "1/6 the optional NLB and Route53 record"
bash "$SAMPLE_DIR/scripts/unexpose.sh" || rc=1

say "2/6 the developer's pod and the namespace"
label="$(ns_label "$NAMESPACE")"
case "$label" in
  ABSENT) echo "  namespace $NAMESPACE is already gone" ;;
  "$SAMPLE")
    kc -n "$NAMESPACE" delete sandboxes --all --wait=true --timeout=300s || { skip "the Sandboxes"; rc=1; }
    kc -n "$NAMESPACE" delete services,configmaps,serviceaccounts,persistentvolumeclaims --all --wait=true --timeout=300s >/dev/null ||
      { skip "objects in $NAMESPACE"; rc=1; }
    kc delete namespace "$NAMESPACE" --wait=true --timeout=300s || { skip "namespace $NAMESPACE"; rc=1; } ;;
  *) skip "namespace $NAMESPACE is not labelled app.kubernetes.io/managed-by=$SAMPLE"; rc=1 ;;
esac

say "3/6 the developer's volume"
if kc_present pv "$PV"; then
  if [[ "$(kc get pv "$PV" -o jsonpath='{.metadata.labels.app\.kubernetes\.io/managed-by}')" == "$SAMPLE" ]]; then
    kc delete pv "$PV" --wait=true --timeout=120s || { skip "volume $PV"; rc=1; }
  else
    skip "volume $PV is not marked as this blueprint's"; rc=1
  fi
fi

say "4/6 the Pod Identity association and the role"
assoc="$(aws eks list-pod-identity-associations --cluster-name "$CLUSTER_NAME" --namespace "$NAMESPACE" \
  --service-account rex --query 'associations[].associationId' --output text)" ||
  { skip "could not list the Pod Identity associations"; rc=1; assoc=""; }
for a in $assoc; do
  arn="$(aws eks describe-pod-identity-association --cluster-name "$CLUSTER_NAME" --association-id "$a" \
    --query association.roleArn --output text)"
  if [[ "$arn" == "arn:aws:iam::$ACCOUNT_ID:role/$ROLE_NAME" ]]; then
    aws eks delete-pod-identity-association --cluster-name "$CLUSTER_NAME" --association-id "$a" >/dev/null &&
      echo "  deleted Pod Identity association $a" || { skip "association $a"; rc=1; }
  else
    skip "association $a points at $arn, not this blueprint's role"; rc=1
  fi
done
if aws_exists NoSuchEntity iam get-role --role-name "$ROLE_NAME" --output json >"$TMP_DIR/role.json"; then
  if [[ "$(jq -r '.Role.Tags[]? | select(.Key=="ManagedBy") | .Value' "$TMP_DIR/role.json")" == "$SAMPLE" ]]; then
    aws iam delete-role-policy --role-name "$ROLE_NAME" --policy-name bedrock-invoke 2>/dev/null
    aws iam delete-role --role-name "$ROLE_NAME" && echo "  deleted role $ROLE_NAME" || { skip "role $ROLE_NAME"; rc=1; }
  else
    skip "role $ROLE_NAME is not marked ManagedBy=$SAMPLE"; rc=1
  fi
fi

say "5/6 the ECR repository"
if aws_exists RepositoryNotFoundException ecr describe-repositories --repository-names "$REPOSITORY" \
    --output json >"$TMP_DIR/repo.json"; then
  arn="$(jq -r '.repositories[0].repositoryArn' "$TMP_DIR/repo.json")"
  if [[ "$(aws ecr list-tags-for-resource --resource-arn "$arn" --query "tags[?Key=='ManagedBy'].Value | [0]" --output text)" == "$SAMPLE" ]]; then
    aws ecr delete-repository --repository-name "$REPOSITORY" --force >/dev/null && echo "  deleted ECR repository $REPOSITORY" ||
      { skip "ECR repository $REPOSITORY"; rc=1; }
  else
    skip "ECR repository $REPOSITORY is not marked ManagedBy=$SAMPLE"; rc=1
  fi
fi

say "6/6 S3 Files: access point, mount targets, file system, security group, role, bucket"
s3f_down || rc=1
[[ $rc == 0 ]] && { rm -f "$STATE_FILE"; echo; echo "Everything the blueprint created is gone. agent-sandbox and the Amazon EFS CSI driver stay."; }
[[ $rc == 0 ]] || echo "Clean up is incomplete: see the SKIPPED lines above." >&2
exit $rc
