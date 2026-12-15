#!/usr/bin/env bash
# Remove what expose.sh created: the Route53 record, the load balancer (by deleting its Service), and a
# hosted zone only when expose.sh created it and it carries the ManagedBy=rex tag. The developer's pod
# keeps running, reachable through connect.sh. Exits non-zero when something was left.
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/common.sh"
load_env
preflight
rc=0
SVC="$SANDBOX-ssh-public"

zone="$(state_get EXPOSE_ZONE_ID)" record="$(state_get EXPOSE_RECORD)"
if [[ -n "$zone" && -n "$record" ]]; then
  rs="$(aws route53 list-resource-record-sets --hosted-zone-id "$zone" --start-record-name "$record." --max-items 1 \
    --query "ResourceRecordSets[?Name=='$record.' && Type=='A'] | [0]" --output json)" ||
    { skip "could not read record $record"; exit 1; }
  if [[ "$rs" != null ]]; then
    want="$(state_get EXPOSE_NLB_DNS)"
    got="$(jq -r '.AliasTarget.DNSName // empty' <<<"$rs")"; got="${got%.}"; got="${got#dualstack.}"
    if [[ "$got" == "$want" ]]; then
      jq -n --argjson r "$rs" '{Changes: [{Action: "DELETE", ResourceRecordSet: $r}]}' >"$TMP_DIR/r53-delete.json"
      aws route53 change-resource-record-sets --hosted-zone-id "$zone" --change-batch "file://$TMP_DIR/r53-delete.json" >/dev/null
      echo "  deleted record $record"
    else
      skip "record $record points at $got, not the load balancer expose.sh made; left as it is"; rc=1
    fi
  fi
  state_put EXPOSE_RECORD ""
fi

label="$(ns_label "$NAMESPACE")" || { skip "could not determine whether namespace $NAMESPACE exists"; exit 1; }
if [[ "$label" != ABSENT && "$label" != "$SAMPLE" ]]; then
  skip "namespace $NAMESPACE is not labelled app.kubernetes.io/managed-by=$SAMPLE; its Services are left as they are"; rc=1
elif [[ "$label" == "$SAMPLE" ]] && kc_present service "$SVC" -n "$NAMESPACE"; then
  dns="$(kc -n "$NAMESPACE" get service "$SVC" -o jsonpath='{.status.loadBalancer.ingress[0].hostname}')"
  kc -n "$NAMESPACE" delete service "$SVC" --wait=true --timeout=300s
  if [[ -n "$dns" ]]; then
    for _ in $(seq 1 60); do
      n="$(aws elbv2 describe-load-balancers --query "length(LoadBalancers[?DNSName=='$dns'])" --output text)" ||
        { skip "could not list the load balancers"; rc=1; break; }
      [[ "$n" == 0 ]] && { echo "  load balancer $dns is gone"; break; }
      sleep 10
    done
    [[ "${n:-1}" == 0 ]] || { skip "load balancer $dns is still there"; rc=1; }
  fi
fi

created="$(state_get EXPOSE_CREATED_ZONE)"
if [[ -n "$created" ]]; then
  # Only Route53's own not-found error means the zone is gone; any other failure stops here.
  if aws_exists NoSuchHostedZone route53 list-tags-for-resource --resource-type hostedzone --resource-id "$created" \
      --query "ResourceTagSet.Tags[?Key=='ManagedBy'].Value | [0]" --output text >"$TMP_DIR/zone-mark.txt"; then
    mark="$(cat "$TMP_DIR/zone-mark.txt")"
  else
    mark=ABSENT
  fi
  if [[ "$mark" == "$SAMPLE" ]]; then
    others="$(aws route53 list-resource-record-sets --hosted-zone-id "$created" \
      --query "length(ResourceRecordSets[?Type!='NS' && Type!='SOA'])" --output text)"
    if [[ "$others" == 0 ]]; then
      aws route53 delete-hosted-zone --id "$created" >/dev/null && echo "  deleted hosted zone $created"
      state_put EXPOSE_CREATED_ZONE ""
    else
      skip "hosted zone $created still has $others records of its own; left as it is"; rc=1
    fi
  elif [[ "$mark" == ABSENT ]]; then
    echo "  hosted zone $created is already gone"; state_put EXPOSE_CREATED_ZONE ""
  else
    skip "hosted zone $created is not marked ManagedBy=$SAMPLE"; rc=1
  fi
fi
exit $rc
