#!/usr/bin/env bash
# Web search for the coding CLIs: the AWS side. Sourced by setup.sh and clean.sh, never run. Needs common.sh.
#
# One Amazon Bedrock AgentCore gateway (MCP, AWS_IAM) with the Web Search connector as its one target, its service role, and
# a second role for the blueprint's search proxy (rex-search, made by the rex-platform chart) that may invoke that one
# gateway and nothing else. Every resource is tagged ManagedBy=rex and auto-delete=no, and is reused or deleted only when it
# carries the mark. The AgentCore pricing page sets what a query costs; nothing here measures it.
WS_CONNECTOR_REGIONS="us-west-2 eu-central-1 ap-southeast-1"   # where the Web Search connector exists (AgentCore Gateway documentation)
WS_GATEWAY_NAME=rex-web-search
WS_GW_ROLE=rex-web-search-gw
WS_PROXY_ROLE=rex-web-search-proxy
WS_PROXY_SA=rex-search                                          # the service account the controller makes for Gateway rex-search
WS_TARGET='{"mcp":{"connector":{"source":{"connectorId":"web-search"},"configurations":[{"name":"WebSearch","parameterValues":{}}]}}}'

ws_agentcore() { aws bedrock-agentcore-control "$@"; }

# ws_role <role> <trust file> <policy name> <policy file>: create the role, or reuse it when it carries the mark and holds
# nothing but its own inline policy; the trust policy and the policy are written again.
ws_role() {
  local role="$1" trust="$2" pname="$3" pfile="$4" attached inline
  if aws_exists NoSuchEntity iam get-role --role-name "$role" --output json >"$TMP_DIR/role.json"; then
    require_mark "role $role" "$(jq -r '.Role.Tags[]? | select(.Key=="ManagedBy") | .Value' "$TMP_DIR/role.json")"
    attached="$(aws iam list-attached-role-policies --role-name "$role" --query 'AttachedPolicies[].PolicyArn' --output text)" ||
      die "could not list the policies attached to role $role"
    [[ -z "$attached" ]] || die "role $role has attached policies ($attached); this blueprint gives it only its own inline policy"
    inline="$(aws iam list-role-policies --role-name "$role" --query 'PolicyNames' --output text)" ||
      die "could not list the inline policies of role $role"
    [[ -z "$inline" || "$inline" == "$pname" ]] || die "role $role has inline policies other than $pname ($inline); not reusing it"
    aws iam update-assume-role-policy --role-name "$role" --policy-document "file://$trust"
    echo "  reusing role $role"
  else
    aws iam create-role --role-name "$role" --assume-role-policy-document "file://$trust" \
      --tags Key=ManagedBy,Value="$SAMPLE" Key=auto-delete,Value=no >/dev/null
    echo "  created role $role"
  fi
  aws iam put-role-policy --role-name "$role" --policy-name "$pname" --policy-document "file://$pfile"
}

# ws_wait <what> <wanted> <aws command that prints the status...>: polls for 150 s; FAILED stops at once.
ws_wait() {
  local what="$1" want="$2" status=""; shift 2
  for _ in $(seq 1 30); do
    status="$("$@")" || die "could not read the status of $what"
    [[ "$status" == "$want" ]] && return 0
    [[ "$status" == *FAILED* ]] && die "$what is $status"
    sleep 5
  done
  die "$what is $status after 150 seconds, not $want"
}

# ws_gateway_id: the id of this blueprint's gateway, or None. A gateway of that name without the mark stops the script.
ws_gateway_id() {
  local id arn mark
  id="$(ws_agentcore list-gateways --query "items[?name=='$WS_GATEWAY_NAME'].gatewayId | [0]" --output text)" ||
    die "could not list the AgentCore gateways"
  if [[ "$id" != None ]]; then
    arn="$(ws_agentcore get-gateway --gateway-identifier "$id" --query gatewayArn --output text)" || die "could not read gateway $id"
    mark="$(ws_agentcore list-tags-for-resource --resource-arn "$arn" --query 'tags.ManagedBy' --output text)" ||
      die "could not read the tags of gateway $id"
    require_mark "AgentCore gateway $id" "$mark"
  fi
  printf '%s\n' "$id"
}

# ws_up: sets WS_HELM_ARGS, the values setup.sh gives the rex-platform chart. With WEB_SEARCH=off it makes nothing.
ws_up() {
  WS_HELM_ARGS=() WS_RESTART=0
  if [[ "$WEB_SEARCH" != on ]]; then echo "  WEB_SEARCH=off: no web search is made; an earlier one stays until clean.sh runs with WEB_SEARCH=on"; return 0; fi
  [[ " $WS_CONNECTOR_REGIONS " == *" $AWS_REGION "* ]] ||
    die "the Web Search connector is in $WS_CONNECTOR_REGIONS, not $AWS_REGION. Set WEB_SEARCH=off in .env to go without it"
  local id arn target rc try
  # An existing gateway is found first, so a reused role keeps the trust policy that names that gateway only. A new role
  # names every gateway of the account until the gateway exists and its id is known.
  id="$(ws_gateway_id)"
  render "$SAMPLE_DIR/deploy/websearch-gateway-trust.json" >"$TMP_DIR/websearch-gateway-trust.json"
  [[ "$id" == None ]] || sed -i "s|gateway/\*|gateway/$id|" "$TMP_DIR/websearch-gateway-trust.json"
  render "$SAMPLE_DIR/deploy/websearch-gateway-policy.json" >"$TMP_DIR/websearch-gateway-policy.json"
  ws_role "$WS_GW_ROLE" "$TMP_DIR/websearch-gateway-trust.json" gateway "$TMP_DIR/websearch-gateway-policy.json"
  if [[ "$id" == None ]]; then
    # A new role can take a few seconds to be usable by the AgentCore service; a refusal is tried again.
    for try in 1 2 3 4 5; do
      rc=0
      id="$(ws_agentcore create-gateway --name "$WS_GATEWAY_NAME" --protocol-type MCP --authorizer-type AWS_IAM \
        --role-arn "arn:aws:iam::$ACCOUNT_ID:role/$WS_GW_ROLE" --tags ManagedBy="$SAMPLE",auto-delete=no \
        --query gatewayId --output text 2>"$TMP_DIR/gw.err")" || rc=$?
      [[ $rc == 0 ]] && break
      [[ $try -lt 5 ]] || { cat "$TMP_DIR/gw.err" >&2; die "could not create the AgentCore gateway $WS_GATEWAY_NAME"; }
      echo "  the gateway was refused; trying again in 10 s"; sleep 10
    done
    echo "  created AgentCore gateway $id"
  else
    echo "  reusing AgentCore gateway $id"
  fi
  ws_wait "gateway $id" READY ws_agentcore get-gateway --gateway-identifier "$id" --query status --output text
  WS_GATEWAY_ARN="$(ws_agentcore get-gateway --gateway-identifier "$id" --query gatewayArn --output text)"
  # The trust policy named every gateway of the account while the role was made first; now it names this one only.
  render "$SAMPLE_DIR/deploy/websearch-gateway-trust.json" | sed "s|gateway/\*|gateway/$id|" >"$TMP_DIR/websearch-gateway-trust-exact.json" &&
    aws iam update-assume-role-policy --role-name "$WS_GW_ROLE" --policy-document "file://$TMP_DIR/websearch-gateway-trust-exact.json" ||
    die "could not limit the trust policy of role $WS_GW_ROLE to gateway $id"
  target="$(ws_agentcore list-gateway-targets --gateway-identifier "$id" --query "items[?name=='web-search'].targetId | [0]" --output text)" ||
    die "could not list the targets of gateway $id"
  if [[ "$target" == None ]]; then
    target="$(ws_agentcore create-gateway-target --gateway-identifier "$id" --name web-search --target-configuration "$WS_TARGET" \
      --credential-provider-configurations '[{"credentialProviderType":"GATEWAY_IAM_ROLE"}]' --query targetId --output text)" ||
      die "could not create the web-search target"
  fi
  ws_wait "target $target" READY ws_agentcore get-gateway-target --gateway-identifier "$id" --target-id "$target" --query status --output text
  # The proxy's role, then its association: the association exists before the proxy pod starts, so the pod has the role's
  # credentials from its first start.
  render "$SAMPLE_DIR/deploy/websearch-proxy-policy.json" >"$TMP_DIR/websearch-proxy-policy.json"
  ws_role "$WS_PROXY_ROLE" "$SAMPLE_DIR/deploy/pod-identity-trust.json" invoke-gateway "$TMP_DIR/websearch-proxy-policy.json"
  local assoc found arn_role mark
  assoc="$(aws eks list-pod-identity-associations --cluster-name "$CLUSTER_NAME" --namespace "$NAMESPACE" \
    --service-account "$WS_PROXY_SA" --query 'associations[0].associationId' --output text)" ||
    die "could not list the Pod Identity associations of $NAMESPACE/$WS_PROXY_SA"
  if [[ "$assoc" == None ]]; then
    # A proxy pod that is already running has no credentials from an association made after it started: setup.sh restarts it.
    WS_RESTART=0; ! kc_present deployment "$WS_PROXY_SA" -n "$NAMESPACE" || WS_RESTART=1
    for try in 1 2 3 4 5 6 7; do
      rc=0
      aws eks create-pod-identity-association --cluster-name "$CLUSTER_NAME" --namespace "$NAMESPACE" --service-account "$WS_PROXY_SA" \
        --role-arn "arn:aws:iam::$ACCOUNT_ID:role/$WS_PROXY_ROLE" --tags ManagedBy="$SAMPLE",auto-delete=no >/dev/null 2>"$TMP_DIR/assoc.err" || rc=$?
      [[ $rc == 0 ]] && break
      grep -q 'Cross-account pass role is not allowed' "$TMP_DIR/assoc.err" && [[ $try -lt 7 ]] ||
        { cat "$TMP_DIR/assoc.err" >&2; die "could not associate $NAMESPACE/$WS_PROXY_SA with role $WS_PROXY_ROLE"; }
      echo "  IAM does not have role $WS_PROXY_ROLE everywhere yet; trying again in 10 s"; sleep 10
    done
    echo "  associated service account $NAMESPACE/$WS_PROXY_SA with role $WS_PROXY_ROLE"
  else
    found="$(aws eks describe-pod-identity-association --cluster-name "$CLUSTER_NAME" --association-id "$assoc" \
      --query '[association.roleArn, association.tags.ManagedBy]' --output text)" || die "could not read the Pod Identity association $assoc"
    read -r arn_role mark <<<"$found"
    require_mark "Pod Identity association $assoc" "$mark"
    [[ "$arn_role" == "arn:aws:iam::$ACCOUNT_ID:role/$WS_PROXY_ROLE" ]] ||
      die "service account $NAMESPACE/$WS_PROXY_SA is associated with $arn_role, not role $WS_PROXY_ROLE"
    echo "  reusing the Pod Identity association $assoc"
  fi
  WS_HELM_ARGS=(--set webSearch.enabled=true --set webSearch.gatewayId="$id")
}

# ws_down: removes what ws_up made, in order: the target, the gateway (after the target is gone), the association, the roles.
# Returns 1 when it skipped something; a lookup that fails is "could not determine", never "gone".
ws_skip() { skip "$*"; WS_BAD=1; }
ws_down() {
  local id arn mark targets t left als a found arn_role keep_gw=0 keep_proxy=0 why_proxy="a Pod Identity association may still use it" why_gw="the AgentCore gateway may still use it"
  WS_BAD=0
  id=None
  # The gateway and both roles have one name per account: with another install in use (SHARED_WHY from shared_use), only this
  # namespace's own association is removed.
  if [[ -n "${SHARED_WHY:-}" ]]; then
    ws_skip "AgentCore gateway $WS_GATEWAY_NAME and its target stay: $SHARED_WHY"; keep_gw=1; keep_proxy=1; why_proxy="$SHARED_WHY"; why_gw="$SHARED_WHY"
  else
    id="$(aws bedrock-agentcore-control list-gateways --query "items[?name=='$WS_GATEWAY_NAME'].gatewayId | [0]" --output text)" ||
      { ws_skip "could not list the AgentCore gateways"; keep_gw=1; id=None; }
  fi
  if [[ "$id" != None ]]; then
    arn="$(ws_agentcore get-gateway --gateway-identifier "$id" --query gatewayArn --output text)" || { ws_skip "gateway $id"; keep_gw=1; arn=""; }
    if [[ -n "$arn" ]]; then
      mark="$(ws_agentcore list-tags-for-resource --resource-arn "$arn" --query 'tags.ManagedBy' --output text)" ||
        { ws_skip "could not read the tags of gateway $id"; keep_gw=1; mark=""; }
      if [[ -n "$mark" && "$mark" != "$SAMPLE" ]]; then ws_skip "AgentCore gateway $id is not marked ManagedBy=$SAMPLE"; keep_gw=1
      elif [[ "$mark" == "$SAMPLE" ]]; then
        targets="$(ws_agentcore list-gateway-targets --gateway-identifier "$id" --query 'items[].targetId' --output text)" ||
          { ws_skip "could not list the targets of gateway $id"; keep_gw=1; targets=""; }
        for t in $targets; do
          ws_agentcore delete-gateway-target --gateway-identifier "$id" --target-id "$t" >/dev/null && echo "  deleting target $t" ||
            { ws_skip "target $t"; keep_gw=1; }
        done
        if [[ $keep_gw == 0 ]]; then
          # A gateway cannot be deleted while a target is still being deleted.
          left=x
          for _ in $(seq 1 30); do
            left="$(ws_agentcore list-gateway-targets --gateway-identifier "$id" --query 'items[].targetId' --output text)" || { left=x; break; }
            [[ -z "$left" ]] && break
            sleep 5
          done
          if [[ -n "$left" ]]; then ws_skip "gateway $id still has targets, or they could not be listed"; keep_gw=1
          elif ws_agentcore delete-gateway --gateway-identifier "$id" >/dev/null; then
            for _ in $(seq 1 30); do aws_exists ResourceNotFoundException bedrock-agentcore-control get-gateway --gateway-identifier "$id" >/dev/null || break; sleep 5; done
            if aws_exists ResourceNotFoundException bedrock-agentcore-control get-gateway --gateway-identifier "$id" >/dev/null; then
              ws_skip "gateway $id is still being deleted"; keep_gw=1
            else echo "  deleted AgentCore gateway $id"; fi
          else ws_skip "gateway $id"; keep_gw=1; fi
        fi
      fi
    fi
  fi
  # The association: only the blueprint's, and the proxy role stays while one may be left.
  als="$(aws eks list-pod-identity-associations --cluster-name "$CLUSTER_NAME" --namespace "$NAMESPACE" --service-account "$WS_PROXY_SA" \
    --query 'associations[].associationId' --output text)" || { ws_skip "could not list the Pod Identity associations of $NAMESPACE/$WS_PROXY_SA"; keep_proxy=1; als=""; }
  for a in $als; do
    found="$(aws eks describe-pod-identity-association --cluster-name "$CLUSTER_NAME" --association-id "$a" \
      --query '[association.roleArn, association.tags.ManagedBy]' --output text)" || { ws_skip "could not read association $a"; keep_proxy=1; continue; }
    read -r arn_role mark <<<"$found"
    if [[ "$arn_role" == "arn:aws:iam::$ACCOUNT_ID:role/$WS_PROXY_ROLE" && "$mark" == "$SAMPLE" ]]; then
      aws eks delete-pod-identity-association --cluster-name "$CLUSTER_NAME" --association-id "$a" >/dev/null &&
        echo "  deleted Pod Identity association $a" || { ws_skip "association $a"; keep_proxy=1; continue; }
      # The role goes only once the association is confirmed gone.
      for _ in $(seq 1 15); do aws_exists ResourceNotFoundException eks describe-pod-identity-association --cluster-name "$CLUSTER_NAME" --association-id "$a" >/dev/null || break; sleep 2; done
      ! aws_exists ResourceNotFoundException eks describe-pod-identity-association --cluster-name "$CLUSTER_NAME" --association-id "$a" >/dev/null ||
        { ws_skip "association $a is still being deleted"; keep_proxy=1; }
    else
      ws_skip "association $a points at $arn_role with ManagedBy=$mark, not this blueprint's; left as it is"; keep_proxy=1
    fi
  done
  ws_delete_role "$WS_PROXY_ROLE" invoke-gateway $keep_proxy "$why_proxy"
  ws_delete_role "$WS_GW_ROLE" gateway $keep_gw "$why_gw"
  return "$WS_BAD"
}

# ws_delete_role <role> <inline policy> <keep: 0|1> <why it stays>: deletes the role when it carries the mark.
ws_delete_role() {
  if [[ "$3" == 1 ]]; then ws_skip "role $1 stays: $4"; return 0; fi
  if aws_exists NoSuchEntity iam get-role --role-name "$1" --output json >"$TMP_DIR/role.json"; then
    if [[ "$(jq -r '.Role.Tags[]? | select(.Key=="ManagedBy") | .Value' "$TMP_DIR/role.json")" == "$SAMPLE" ]]; then
      aws iam delete-role-policy --role-name "$1" --policy-name "$2" 2>/dev/null
      aws iam delete-role --role-name "$1" >/dev/null && echo "  deleted role $1" || ws_skip "role $1"
    else
      ws_skip "role $1 is not marked ManagedBy=$SAMPLE"
    fi
  fi
}
