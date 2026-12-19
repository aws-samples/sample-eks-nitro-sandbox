#!/usr/bin/env bash
# The developer's workspace: one Amazon S3 Files file system, one access point per developer.
# Sourced by setup.sh and clean.sh, never run. Needs common.sh.
#
# The Amazon EFS CSI driver (3.5.1 or newer, with a Pod Identity association on efs-csi-node-sa)
# is a shared install: this file reads it and never changes it.
S3F_MIN_DRIVER=3.5.1
S3F_TAGS="Key=ManagedBy,Value=rex Key=auto-delete,Value=no"

# The names come from .env, which load_env has read by the time this runs (this file is sourced first).
s3f_names() {
  : "${S3F_BUCKET:=rex-s3f}" "${S3F_ROLE:=rex-s3f-sync}" "${S3F_SG_NAME:=rex-s3f-nfs}"   # the account and Region are added below
  S3F_BUCKET_NAME="$S3F_BUCKET-$ACCOUNT_ID-$AWS_REGION"; S3F_FS_ID="$(state_get S3F_FS_ID)"
}

# s3f_check_driver: stops with the reader's step when the shared driver is missing or too old,
# and sets S3F_NODE_ROLE_ARN to the role the node service account uses.
s3f_check_driver() {
  local v="" assoc
  if aws_exists ResourceNotFoundException eks describe-addon --cluster-name "$CLUSTER_NAME" \
      --addon-name aws-efs-csi-driver --query addon.addonVersion --output text >"$TMP_DIR/addon.txt"; then
    v="$(cat "$TMP_DIR/addon.txt")"
  else
    v="$(kc -n kube-system get daemonset efs-csi-node --ignore-not-found \
      -o jsonpath='{.spec.template.spec.containers[?(@.name=="efs-plugin")].image}')" ||
      die "could not read the efs-csi-node daemonset"
    v="${v##*:}"
  fi
  v="${v#v}"; v="${v%%-*}"
  [[ "$v" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] ||
    die "the Amazon EFS CSI driver was not found on $CLUSTER_NAME, and S3 Files needs $S3F_MIN_DRIVER or newer. Install the add-on once, then run this again:
  aws eks create-addon --cluster-name $CLUSTER_NAME --region $AWS_REGION --addon-name aws-efs-csi-driver --addon-version v3.5.1-eksbuild.1
(the home page's \"Install the Amazon EFS CSI driver\" step has the roles and Pod Identity associations to make first)"
  [[ "$(printf '%s\n%s\n' "$S3F_MIN_DRIVER" "$v" | sort -V | head -1)" == "$S3F_MIN_DRIVER" ]] ||
    die "the Amazon EFS CSI driver is $v and S3 Files needs $S3F_MIN_DRIVER or newer. Update the add-on, then run this again:
  aws eks update-addon --cluster-name $CLUSTER_NAME --region $AWS_REGION --addon-name aws-efs-csi-driver"
  assoc="$(aws eks list-pod-identity-associations --cluster-name "$CLUSTER_NAME" --namespace kube-system \
    --service-account efs-csi-node-sa --query 'associations[0].associationId' --output text)" ||
    die "could not list the Pod Identity associations of the driver"
  [[ "$assoc" != None ]] ||
    die "the driver's service account efs-csi-node-sa has no Pod Identity association, and S3 Files mounts with IAM. This blueprint does not change a shared install. Give the node service account a role (the Prerequisites on the page create one), then run this again:
  NODE_ROLE_ARN=   # the node role from the home page's EFS CSI driver step, for example arn:aws:iam::$ACCOUNT_ID:role/$CLUSTER_NAME-efs-csi-node
  aws eks create-pod-identity-association --cluster-name $CLUSTER_NAME --region $AWS_REGION \\
    --namespace kube-system --service-account efs-csi-node-sa --role-arn \"\$NODE_ROLE_ARN\""
  S3F_NODE_ROLE_ARN="$(aws eks describe-pod-identity-association --cluster-name "$CLUSTER_NAME" \
    --association-id "$assoc" --query association.roleArn --output text)"
  echo "  driver $v, node role $S3F_NODE_ROLE_ARN (read, not changed)"
}

s3f_render() { render "$1" | sed -e "s|<S3F_BUCKET_ARN>|arn:aws:s3:::$S3F_BUCKET_NAME|g" \
  -e "s|<S3F_FS_ARN>|${S3F_FS_ARN:-arn:aws:s3files:$AWS_REGION:$ACCOUNT_ID:file-system/*}|g" \
  -e "s|<S3F_NODE_ROLE_ARN>|${S3F_NODE_ROLE_ARN:-}|g"; }

# s3f_up: the bucket, the synchronization role, the file system, its mount targets and its policy.
s3f_up() {
  s3f_names
  local mark
  if aws_exists 404 s3api head-bucket --bucket "$S3F_BUCKET_NAME" >/dev/null; then
    mark="$(aws s3api get-bucket-tagging --bucket "$S3F_BUCKET_NAME" --query "TagSet[?Key=='ManagedBy'].Value | [0]" --output text)" ||
      die "could not read the tags of bucket $S3F_BUCKET_NAME"
    require_mark "bucket $S3F_BUCKET_NAME" "$mark"
  else
    aws s3api create-bucket --bucket "$S3F_BUCKET_NAME" --create-bucket-configuration "LocationConstraint=$AWS_REGION" >/dev/null
    aws s3api put-bucket-tagging --bucket "$S3F_BUCKET_NAME" \
      --tagging "TagSet=[{Key=ManagedBy,Value=$SAMPLE},{Key=auto-delete,Value=no}]"
  fi
  aws s3api put-bucket-versioning --bucket "$S3F_BUCKET_NAME" --versioning-configuration Status=Enabled
  # S3 Files needs versioning, so every sync of a changed file keeps the old version. The rule expires the old versions
  # after a day, and the delete markers and unfinished uploads with them. Current objects stay. The bucket is the blueprint's own.
  # The call replaces the bucket's whole lifecycle configuration, so a bucket that has rules of its own is left alone.
  if aws_exists NoSuchLifecycleConfiguration s3api get-bucket-lifecycle-configuration --bucket "$S3F_BUCKET_NAME" --query 'Rules[].ID' --output text >"$TMP_DIR/s3f-lifecycle-ids.txt"; then
    [[ "$(cat "$TMP_DIR/s3f-lifecycle-ids.txt")" == expire-old-versions ]] ||
      die "bucket $S3F_BUCKET_NAME has lifecycle rules of its own ($(cat "$TMP_DIR/s3f-lifecycle-ids.txt")), and this blueprint replaces the whole configuration. Remove them, or set S3F_BUCKET to another name"
  fi
  aws s3api put-bucket-lifecycle-configuration --bucket "$S3F_BUCKET_NAME" --lifecycle-configuration "file://$SAMPLE_DIR/deploy/s3f-lifecycle.json" >/dev/null
  aws s3api put-bucket-encryption --bucket "$S3F_BUCKET_NAME" \
    --server-side-encryption-configuration '{"Rules":[{"ApplyServerSideEncryptionByDefault":{"SSEAlgorithm":"AES256"}}]}'
  aws s3api put-public-access-block --bucket "$S3F_BUCKET_NAME" \
    --public-access-block-configuration BlockPublicAcls=true,IgnorePublicAcls=true,BlockPublicPolicy=true,RestrictPublicBuckets=true
  s3f_render "$SAMPLE_DIR/deploy/s3f-bucket-policy.json" >"$TMP_DIR/s3f-bucket-policy.json"
  aws s3api put-bucket-policy --bucket "$S3F_BUCKET_NAME" --policy "file://$TMP_DIR/s3f-bucket-policy.json"

  if aws_exists NoSuchEntity iam get-role --role-name "$S3F_ROLE" --output json >"$TMP_DIR/s3frole.json"; then
    require_mark "role $S3F_ROLE" "$(jq -r '.Role.Tags[]? | select(.Key=="ManagedBy") | .Value' "$TMP_DIR/s3frole.json")"
  else
    s3f_render "$SAMPLE_DIR/deploy/s3f-sync-trust.json" >"$TMP_DIR/s3f-trust.json"
    aws iam create-role --role-name "$S3F_ROLE" --assume-role-policy-document "file://$TMP_DIR/s3f-trust.json" \
      --tags $S3F_TAGS >/dev/null
  fi
  s3f_render "$SAMPLE_DIR/deploy/s3f-sync-policy.json" >"$TMP_DIR/s3f-sync-policy.json"
  aws iam put-role-policy --role-name "$S3F_ROLE" --policy-name s3f-sync --policy-document "file://$TMP_DIR/s3f-sync-policy.json"

  if [[ -z "$S3F_FS_ID" ]]; then
    S3F_FS_ID="$(aws s3files list-file-systems --query "fileSystems[?bucket=='arn:aws:s3:::$S3F_BUCKET_NAME' && status!='deleted'].fileSystemId | [0]" --output text)" ||
      die "could not list the S3 Files file systems"
    if [[ "$S3F_FS_ID" == None ]]; then
      sleep 10   # a new role takes a few seconds to be usable by S3 Files
      S3F_FS_ID="$(aws s3files create-file-system --bucket "arn:aws:s3:::$S3F_BUCKET_NAME" \
        --role-arn "arn:aws:iam::$ACCOUNT_ID:role/$S3F_ROLE" --tags key=ManagedBy,value="$SAMPLE" key=auto-delete,value=no \
        --query fileSystemId --output text)"
    fi
    state_put S3F_FS_ID "$S3F_FS_ID"
  fi
  S3F_FS_ARN="arn:aws:s3files:$AWS_REGION:$ACCOUNT_ID:file-system/$S3F_FS_ID"
  mark="$(aws s3files list-tags-for-resource --resource-id "$S3F_FS_ARN" --query "tags[?key=='ManagedBy'].value | [0]" --output text)" ||
    die "could not read the tags of file system $S3F_FS_ID"
  require_mark "S3 Files file system $S3F_FS_ID" "$mark"
  wait_status "file system $S3F_FS_ID" available aws s3files get-file-system --file-system-id "$S3F_FS_ID" --query status --output text
  s3f_render "$SAMPLE_DIR/deploy/s3f-sync-trust.json" >"$TMP_DIR/s3f-trust.json"
  aws iam update-assume-role-policy --role-name "$S3F_ROLE" --policy-document "file://$TMP_DIR/s3f-trust.json"

  local vpc cluster_sg sg
  vpc="$(aws eks describe-cluster --name "$CLUSTER_NAME" --query cluster.resourcesVpcConfig.vpcId --output text)"
  cluster_sg="$(aws eks describe-cluster --name "$CLUSTER_NAME" --query cluster.resourcesVpcConfig.clusterSecurityGroupId --output text)"
  sg="$(aws ec2 describe-security-groups --filters "Name=vpc-id,Values=$vpc" "Name=group-name,Values=$S3F_SG_NAME" \
    --query 'SecurityGroups[0].GroupId' --output text)" || die "could not look up the security group"
  if [[ "$sg" == None ]]; then
    sg="$(aws ec2 create-security-group --group-name "$S3F_SG_NAME" --vpc-id "$vpc" \
      --description "NFS from the EKS cluster security group, rex blueprint" \
      --tag-specifications "ResourceType=security-group,Tags=[{Key=Name,Value=$S3F_SG_NAME},{Key=ManagedBy,Value=$SAMPLE},{Key=auto-delete,Value=no}]" \
      --query GroupId --output text)"
    aws ec2 authorize-security-group-ingress --group-id "$sg" --protocol tcp --port 2049 --source-group "$cluster_sg" >/dev/null
  else
    require_mark "security group $sg" "$(aws ec2 describe-security-groups --group-ids "$sg" \
      --query "SecurityGroups[0].Tags[?Key=='ManagedBy'].Value | [0]" --output text)"
  fi
  state_put S3F_SG_ID "$sg"
  # One mount target per Availability Zone the cluster's subnets are in, and each one available.
  # Every lookup is a checked assignment: a failed lookup stops here instead of creating nothing.
  local subnets rows az subnet have want="" st s pending=""
  subnets="$(aws eks describe-cluster --name "$CLUSTER_NAME" --query cluster.resourcesVpcConfig.subnetIds --output text)" ||
    die "could not read the cluster's subnets"
  [[ -n "$subnets" && "$subnets" != None ]] || die "cluster $CLUSTER_NAME lists no subnets"
  rows="$(aws ec2 describe-subnets --subnet-ids $subnets --query 'Subnets[].[AvailabilityZoneId,SubnetId]' --output text)" ||
    die "could not describe the cluster's subnets"
  have="$(aws s3files list-mount-targets --file-system-id "$S3F_FS_ID" --query 'mountTargets[].availabilityZoneId' --output text | tr "\t" " ")" ||
    die "could not list the mount targets"
  while read -r az subnet; do
    [[ -n "$az" && " $want " != *" $az "* ]] || continue
    want="$want $az"
    [[ " $have " == *" $az "* ]] && continue
    # A mount target cannot be tagged. It belongs to the file system, which carries the mark.
    aws s3files create-mount-target --file-system-id "$S3F_FS_ID" --subnet-id "$subnet" --security-groups "$sg" >/dev/null ||
      die "could not create a mount target in $az"
  done <<<"$rows"
  [[ -n "$want" ]] || die "found no Availability Zone for the cluster's subnets"
  for _ in $(seq 1 120); do
    st="$(aws s3files list-mount-targets --file-system-id "$S3F_FS_ID" --query 'mountTargets[].[availabilityZoneId,status]' --output text)" ||
      die "could not list the mount targets"
    pending=""
    for az in $want; do
      s="$(awk -v z="$az" '$1 == z {print $2; exit}' <<<"$st")"
      case "$s" in
        available) ;;
        creating|updating|"") pending="$pending $az" ;;
        *) die "the mount target in $az is $s, not available" ;;
      esac
    done
    [[ -z "$pending" ]] && break
    sleep 5
  done
  [[ -z "$pending" ]] || die "the mount targets in$pending are not available after ten minutes"
  s3f_render "$SAMPLE_DIR/deploy/s3f-fs-policy.json" >"$TMP_DIR/s3f-fs-policy.json"
  aws s3files put-file-system-policy --file-system-id "$S3F_FS_ID" --policy "file://$TMP_DIR/s3f-fs-policy.json" >/dev/null
  echo "  S3 Files file system $S3F_FS_ID is available, with its policy"
}

# s3f_developer: one access point rooted at /developers/<developer>, owned by uid and gid 1000 (the
# developer in the image). The static volume that uses it is in the rex-developer chart. Idempotent.
# Sets S3F_AP_ID.
s3f_developer() {
  local ap name="rex-$DEVELOPER"
  s3f_names
  ap="$(aws s3files list-access-points --file-system-id "$S3F_FS_ID" \
    --query "accessPoints[?name=='$name' && status!='deleted'].accessPointId | [0]" --output text)" ||
    die "could not list the access points"
  if [[ "$ap" == None ]]; then
    aws s3files create-access-point --file-system-id "$S3F_FS_ID" --client-token "$name-$(date +%s)" \
      --tags "key=Name,value=$name" key=ManagedBy,value="$SAMPLE" key=auto-delete,value=no \
      --posix-user uid=1000,gid=1000 \
      --root-directory "path=/developers/$DEVELOPER,creationPermissions={ownerUid=1000,ownerGid=1000,permissions=0700}" >/dev/null
    ap="$(aws s3files list-access-points --file-system-id "$S3F_FS_ID" \
      --query "accessPoints[?name=='$name' && status!='deleted'].accessPointId | [0]" --output text)"
  fi
  wait_status "access point $name" available aws s3files get-access-point --access-point-id "$ap" --query status --output text
  require_mark "access point $name" "$(aws s3files get-access-point --access-point-id "$ap" \
    --query "tags[?key=='ManagedBy'].value | [0]" --output text)"
  S3F_AP_ID="$ap"
  echo "  developer $DEVELOPER: access point $ap"
}

# s3f_down: removes, in order, the access points, the mount targets, the file system, the security
# group, the synchronization role and the bucket, each only when it carries the mark. The releases (and so the
# volumes that use them) are removed before this runs. Returns non-zero when something was skipped.
s3f_down() {
  s3f_names
  local rc=0 fs mark id sg vpc
  fs="$(aws s3files list-file-systems --query "fileSystems[?bucket=='arn:aws:s3:::$S3F_BUCKET_NAME' && status!='deleted'].fileSystemId | [0]" --output text)" ||
    { skip "could not list the S3 Files file systems"; return 1; }
  if [[ "$fs" != None ]]; then
    mark="$(aws s3files list-tags-for-resource --resource-id "arn:aws:s3files:$AWS_REGION:$ACCOUNT_ID:file-system/$fs" \
      --query "tags[?key=='ManagedBy'].value | [0]" --output text)" || { skip "could not read the tags of file system $fs"; return 1; }
    [[ "$mark" == "$SAMPLE" ]] || { skip "file system $fs is not marked ManagedBy=$SAMPLE"; return 1; }
    for id in $(aws s3files list-access-points --file-system-id "$fs" --query "accessPoints[?status!='deleted'].accessPointId" --output text); do
      aws s3files delete-access-point --access-point-id "$id" >/dev/null || { skip "access point $id"; rc=1; }
    done
    for id in $(aws s3files list-mount-targets --file-system-id "$fs" --query 'mountTargets[].mountTargetId' --output text); do
      aws s3files delete-mount-target --mount-target-id "$id" >/dev/null || { skip "mount target $id"; rc=1; }
    done
    for _ in $(seq 1 60); do
      mark="$(aws s3files list-mount-targets --file-system-id "$fs" --query 'mountTargets[].mountTargetId' --output text)" || { mark=x; break; }
      [[ -z "$mark" ]] && break
      sleep 5
    done
    [[ -z "$mark" ]] || { skip "file system $fs still has mount targets, or they could not be listed"; return 1; }
    for _ in $(seq 1 60); do
      mark="$(aws s3files list-access-points --file-system-id "$fs" --query "accessPoints[?status!='deleted'].accessPointId" --output text)" || { mark=x; break; }
      [[ -z "$mark" ]] && break
      sleep 5
    done
    [[ -z "$mark" ]] || { skip "file system $fs still has access points, or they could not be listed"; return 1; }
    # A file system refuses deletion while it still has data to export to the bucket. Wait for the export
    # (up to 15 minutes) rather than force-deleting, which would drop files the bucket has not received.
    local out rc waited=""
    for _ in $(seq 1 90); do
      rc=0; out="$(aws s3files delete-file-system --file-system-id "$fs" 2>&1 >/dev/null)" || rc=$?
      [[ $rc -eq 0 ]] && break
      [[ "$out" == *"pending export"* ]] || { printf '%s\n' "$out" >&2; skip "file system $fs"; return 1; }
      [[ -n "${waited:-}" ]] || { echo "  file system $fs still has data to export to the bucket; waiting"; waited=1; }
      sleep 10
    done
    [[ $rc -eq 0 ]] || { skip "file system $fs still had data to export after 15 minutes; run clean.sh again"; return 1; }
    for _ in $(seq 1 60); do
      mark="$(aws s3files list-file-systems --query "fileSystems[?fileSystemId=='$fs' && status!='deleted'].fileSystemId | [0]" --output text)" || { mark=x; break; }
      [[ "$mark" == None ]] && break
      sleep 5
    done
    [[ "$mark" == None ]] || { skip "file system $fs is still being deleted, or could not be read"; return 1; }
  fi

  vpc="$(aws eks describe-cluster --name "$CLUSTER_NAME" --query cluster.resourcesVpcConfig.vpcId --output text)" ||
    { skip "could not read the cluster's VPC"; return 1; }
  sg="$(aws ec2 describe-security-groups --filters "Name=vpc-id,Values=$vpc" "Name=group-name,Values=$S3F_SG_NAME" \
    --query 'SecurityGroups[0].GroupId' --output text)" || { skip "could not look up the security group"; return 1; }
  if [[ "$sg" != None ]]; then
    mark="$(aws ec2 describe-security-groups --group-ids "$sg" --query "SecurityGroups[0].Tags[?Key=='ManagedBy'].Value | [0]" --output text)" ||
      { skip "could not read the tags of security group $sg"; return 1; }
    if [[ "$mark" == "$SAMPLE" ]]; then
      # The network interfaces of the mount targets release the group a little after they are deleted.
      for _ in $(seq 1 30); do aws ec2 delete-security-group --group-id "$sg" >/dev/null 2>&1 && break; sleep 10; done
      if aws_exists InvalidGroup.NotFound ec2 describe-security-groups --group-ids "$sg" >/dev/null; then
        skip "security group $sg is still in use"; rc=1
      fi
    else
      skip "security group $sg is not marked ManagedBy=$SAMPLE"; rc=1
    fi
  fi
  [[ $rc == 0 ]] || { skip "the synchronization role and bucket stay while the file system may still exist"; return 1; }

  if aws_exists NoSuchEntity iam get-role --role-name "$S3F_ROLE" --output json >"$TMP_DIR/s3frole.json"; then
    if [[ "$(jq -r '.Role.Tags[]? | select(.Key=="ManagedBy") | .Value' "$TMP_DIR/s3frole.json")" == "$SAMPLE" ]]; then
      aws iam delete-role-policy --role-name "$S3F_ROLE" --policy-name s3f-sync || { skip "role policy of $S3F_ROLE"; rc=1; }
      aws iam delete-role --role-name "$S3F_ROLE" || { skip "role $S3F_ROLE"; rc=1; }
    else
      skip "role $S3F_ROLE is not marked ManagedBy=$SAMPLE"; rc=1
    fi
  fi
  if aws_exists 404 s3api head-bucket --bucket "$S3F_BUCKET_NAME" >/dev/null; then
    mark="$(aws s3api get-bucket-tagging --bucket "$S3F_BUCKET_NAME" --query "TagSet[?Key=='ManagedBy'].Value | [0]" --output text)" ||
      { skip "could not read the tags of bucket $S3F_BUCKET_NAME"; return 1; }
    if [[ "$mark" == "$SAMPLE" ]]; then
      # A versioned bucket is emptied version by version, delete markers included, 1000 at a time (the most one
      # call takes), until a listing is empty or S3F_EMPTY_SECONDS (30 minutes) has passed. A bucket that S3 Files
      # has synced for weeks can hold hundreds of thousands of them.
      local n=1 limit="${S3F_EMPTY_SECONDS:-1800}" deadline
      deadline=$((SECONDS + limit))
      while ((n > 0)); do
        ((SECONDS < deadline)) || { skip "bucket $S3F_BUCKET_NAME still holds object versions after $limit s; run clean.sh again"; return 1; }
        aws s3api list-object-versions --bucket "$S3F_BUCKET_NAME" --max-items 1000 --output json |
          jq -c '{Objects: [((.Versions // []) + (.DeleteMarkers // []))[] | {Key, VersionId}], Quiet: true}' >"$TMP_DIR/s3f-versions.json" ||
          { skip "could not list the object versions of bucket $S3F_BUCKET_NAME"; return 1; }
        n="$(jq '.Objects | length' "$TMP_DIR/s3f-versions.json")" || { skip "could not read the list of object versions"; return 1; }
        ((n > 0)) || break
        aws s3api delete-objects --bucket "$S3F_BUCKET_NAME" --delete "file://$TMP_DIR/s3f-versions.json" --output json >"$TMP_DIR/s3f-deleted.json" &&
          [[ "$(jq -s '(.[0].Errors // []) | length' "$TMP_DIR/s3f-deleted.json")" == 0 ]] ||
          { skip "object versions of bucket $S3F_BUCKET_NAME"; return 1; }
      done
      aws s3api delete-bucket --bucket "$S3F_BUCKET_NAME" || { skip "bucket $S3F_BUCKET_NAME"; rc=1; }
    else
      skip "bucket $S3F_BUCKET_NAME is not marked ManagedBy=$SAMPLE"; rc=1
    fi
  fi
  return $rc
}
