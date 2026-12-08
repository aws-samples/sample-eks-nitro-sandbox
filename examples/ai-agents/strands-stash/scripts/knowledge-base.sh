#!/usr/bin/env bash
# The managed knowledge base the Gateway's knowledge-base target reads: an S3 bucket holding
# the runbooks, a service role, the knowledge base and its data source. Sourced by setup.sh
# and clean.sh after common.sh. Every resource carries ManagedBy=strands-stash and
# auto-delete=no, and is reused or deleted only when it carries the ManagedBy mark.

# create_kb: sets KB_ID and KB_ARN. Needs ACCOUNT_ID, AWS_REGION and SAMPLE_DIR.
create_kb() {
  local tags='Key=ManagedBy,Value='"$SAMPLE"' Key=auto-delete,Value=no' rc

  # The bucket. A new bucket blocks public access by default.
  if aws_exists 404 s3api head-bucket --bucket "$KB_BUCKET" >/dev/null; then
    require_mark "bucket $KB_BUCKET" "$(aws s3api get-bucket-tagging --bucket "$KB_BUCKET" \
      --query "TagSet[?Key=='ManagedBy'].Value | [0]" --output text)"
  else
    if [[ "$AWS_REGION" == us-east-1 ]]; then
      aws s3api create-bucket --bucket "$KB_BUCKET" >/dev/null
    else
      aws s3api create-bucket --bucket "$KB_BUCKET" --create-bucket-configuration "LocationConstraint=$AWS_REGION" >/dev/null
    fi
    aws s3api put-public-access-block --bucket "$KB_BUCKET" --public-access-block-configuration \
      BlockPublicAcls=true,IgnorePublicAcls=true,BlockPublicPolicy=true,RestrictPublicBuckets=true
    aws s3api put-bucket-tagging --bucket "$KB_BUCKET" \
      --tagging "TagSet=[{Key=ManagedBy,Value=$SAMPLE},{Key=auto-delete,Value=no}]"
  fi
  aws s3 cp "$SAMPLE_DIR/runbooks" "s3://$KB_BUCKET/runbooks/" --recursive --only-show-errors

  # The service role the knowledge base uses to read the bucket.
  if aws_exists NoSuchEntity iam get-role --role-name "$KB_ROLE_NAME" --output json >"$TMP_DIR/kbrole.json"; then
    require_mark "role $KB_ROLE_NAME" "$(jq -r '.Role.Tags[]? | select(.Key=="ManagedBy") | .Value' "$TMP_DIR/kbrole.json")"
  else
    render "$SAMPLE_DIR/deploy/kb-trust.json" >"$TMP_DIR/kb-trust.json"
    aws iam create-role --role-name "$KB_ROLE_NAME" --assume-role-policy-document "file://$TMP_DIR/kb-trust.json" \
      --tags $tags >/dev/null
    sleep 15   # a new role takes a few seconds to be usable by the service
  fi
  render "$SAMPLE_DIR/deploy/kb-role-policy.json" >"$TMP_DIR/kb-role-policy.json"
  aws iam put-role-policy --role-name "$KB_ROLE_NAME" --policy-name strands-stash-kb --policy-document "file://$TMP_DIR/kb-role-policy.json"

  # The knowledge base. It is a managed knowledge base: the Gateway's connector supports only those.
  KB_ID="$(aws bedrock-agent list-knowledge-bases --query "knowledgeBaseSummaries[?name=='$KB_NAME'].knowledgeBaseId | [0]" --output text)" ||
    die "could not list the knowledge bases"
  if [[ "$KB_ID" == None ]]; then
    KB_ID="$(aws bedrock-agent create-knowledge-base --name "$KB_NAME" --role-arn "arn:aws:iam::$ACCOUNT_ID:role/$KB_ROLE_NAME" \
      --knowledge-base-configuration '{"type":"MANAGED","managedKnowledgeBaseConfiguration":{"embeddingModelType":"MANAGED"}}' \
      --tags ManagedBy="$SAMPLE",auto-delete=no --query knowledgeBase.knowledgeBaseId --output text)"
  fi
  KB_ARN="arn:aws:bedrock:$AWS_REGION:$ACCOUNT_ID:knowledge-base/$KB_ID"
  local mark
  mark="$(aws bedrock-agent list-tags-for-resource --resource-arn "$KB_ARN" --query 'tags.ManagedBy' --output text)" ||
    die "could not read the tags of knowledge base $KB_ID"
  require_mark "knowledge base $KB_ID" "$mark"
  # Now that the knowledge base exists, the role trusts only it.
  render "$SAMPLE_DIR/deploy/kb-trust.json" | sed "s|knowledge-base/\*|knowledge-base/$KB_ID|" >"$TMP_DIR/kb-trust.json"
  aws iam update-assume-role-policy --role-name "$KB_ROLE_NAME" --policy-document "file://$TMP_DIR/kb-trust.json"
  wait_status "knowledge base $KB_ID" ACTIVE aws bedrock-agent get-knowledge-base --knowledge-base-id "$KB_ID" --query knowledgeBase.status --output text

  # The data source over the runbooks, then one ingestion job.
  local ds
  ds="$(aws bedrock-agent list-data-sources --knowledge-base-id "$KB_ID" --query "dataSourceSummaries[?name=='runbooks'].dataSourceId | [0]" --output text)" ||
    die "could not list the data sources of knowledge base $KB_ID"
  if [[ "$ds" == None ]]; then
    render "$SAMPLE_DIR/deploy/kb-data-source.json" >"$TMP_DIR/kb-data-source.json"
    ds="$(aws bedrock-agent create-data-source --name runbooks --knowledge-base-id "$KB_ID" \
      --data-source-configuration "file://$TMP_DIR/kb-data-source.json" --query dataSource.dataSourceId --output text)"
  fi
  wait_status "data source $ds" AVAILABLE aws bedrock-agent get-data-source --knowledge-base-id "$KB_ID" --data-source-id "$ds" --query dataSource.status --output text
  local job
  job="$(aws bedrock-agent start-ingestion-job --knowledge-base-id "$KB_ID" --data-source-id "$ds" --query ingestionJob.ingestionJobId --output text)"
  wait_status "ingestion job $job" COMPLETE aws bedrock-agent get-ingestion-job --knowledge-base-id "$KB_ID" --data-source-id "$ds" --ingestion-job-id "$job" --query ingestionJob.status --output text
  export KB_ID KB_ARN
  state_put KB_ID "$KB_ID"
}

# delete_kb: removes the knowledge base, its role and its bucket, each only when it carries the mark.
# Returns non-zero when something was skipped or could not be checked.
delete_kb() {
  local rc=0 id arn mark
  id="$(aws bedrock-agent list-knowledge-bases --query "knowledgeBaseSummaries[?name=='$KB_NAME'].knowledgeBaseId | [0]" --output text)" ||
    { skip "could not list the knowledge bases"; return 1; }
  if [[ "$id" != None ]]; then
    arn="arn:aws:bedrock:$AWS_REGION:$ACCOUNT_ID:knowledge-base/$id"
    mark="$(aws bedrock-agent list-tags-for-resource --resource-arn "$arn" --query 'tags.ManagedBy' --output text)" ||
      { skip "could not read the tags of knowledge base $id"; return 1; }
    if [[ "$mark" != "$SAMPLE" ]]; then skip "knowledge base $id is not marked ManagedBy=$SAMPLE"; return 1; fi
    local sources left=x
    sources="$(aws bedrock-agent list-data-sources --knowledge-base-id "$id" --query 'dataSourceSummaries[].dataSourceId' --output text)" ||
      { skip "could not list the data sources of knowledge base $id"; return 1; }
    for ds in $sources; do
      aws bedrock-agent delete-data-source --knowledge-base-id "$id" --data-source-id "$ds" >/dev/null || { skip "data source $ds"; rc=1; }
    done
    # A data source with dataDeletionPolicy DELETE was seen DELETING for more than 5 minutes.
    for _ in $(seq 1 120); do
      left="$(aws bedrock-agent list-data-sources --knowledge-base-id "$id" --query 'dataSourceSummaries[].dataSourceId' --output text)" ||
        { left=x; break; }
      [[ -z "$left" ]] && break
      sleep 10
    done
    [[ -z "$left" ]] || { skip "knowledge base $id still has data sources, or they could not be listed"; return 1; }
    aws bedrock-agent delete-knowledge-base --knowledge-base-id "$id" >/dev/null || { skip "knowledge base $id"; rc=1; }
    for _ in $(seq 1 60); do
      aws_exists ResourceNotFoundException bedrock-agent get-knowledge-base --knowledge-base-id "$id" >/dev/null || break
      sleep 5
    done
    ! aws_exists ResourceNotFoundException bedrock-agent get-knowledge-base --knowledge-base-id "$id" >/dev/null ||
      { skip "knowledge base $id is still being deleted"; rc=1; }
  fi
  [[ $rc == 0 ]] || { skip "the knowledge base role and bucket stay while the knowledge base may still exist"; return 1; }

  if aws_exists NoSuchEntity iam get-role --role-name "$KB_ROLE_NAME" --output json >"$TMP_DIR/kbrole.json"; then
    if [[ "$(jq -r '.Role.Tags[]? | select(.Key=="ManagedBy") | .Value' "$TMP_DIR/kbrole.json")" == "$SAMPLE" ]]; then
      aws iam delete-role-policy --role-name "$KB_ROLE_NAME" --policy-name strands-stash-kb || { skip "knowledge base role policy"; rc=1; }
      aws iam delete-role --role-name "$KB_ROLE_NAME" || { skip "role $KB_ROLE_NAME"; rc=1; }
    else
      skip "role $KB_ROLE_NAME is not marked ManagedBy=$SAMPLE"; rc=1
    fi
  fi
  if aws_exists 404 s3api head-bucket --bucket "$KB_BUCKET" >/dev/null; then
    mark="$(aws s3api get-bucket-tagging --bucket "$KB_BUCKET" --query "TagSet[?Key=='ManagedBy'].Value | [0]" --output text)" ||
      { skip "could not read the tags of bucket $KB_BUCKET"; return 1; }
    if [[ "$mark" == "$SAMPLE" ]]; then
      aws s3 rm "s3://$KB_BUCKET" --recursive --only-show-errors || { skip "objects of bucket $KB_BUCKET"; rc=1; }
      aws s3api delete-bucket --bucket "$KB_BUCKET" || { skip "bucket $KB_BUCKET"; rc=1; }
    else
      skip "bucket $KB_BUCKET is not marked ManagedBy=$SAMPLE"; rc=1
    fi
  fi
  return $rc
}
