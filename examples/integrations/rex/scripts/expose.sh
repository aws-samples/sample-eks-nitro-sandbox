#!/usr/bin/env bash
# Optional: an address Rex for iOS can reach. Adds one internet-facing Network Load Balancer for SSH
# (port 22 to the pod's 2222) that only SOURCE_RANGES can reach, and a Route53 name for it.
#   SOURCE_RANGES      required, comma-separated IPv4 addresses as /32, such as 203.0.113.10/32 (your public address)
#   HOSTED_ZONE_ID     a public hosted zone you already have, or
#   HOSTED_ZONE_NAME   its name, or
#   CREATE_ZONE        a domain to create a new public hosted zone for (delegate it at your registrar)
#   RECORD_NAME        optional; default rex-<developer>.<zone name>
# With no zone setting, the NLB's own DNS name is the address. unexpose.sh removes what this creates.
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/common.sh"
load_env
# Each entry is one IPv4 address as a /32, so the load balancer admits single addresses only. Checked
# before anything is called, and written back in canonical form.
[[ -n "${SOURCE_RANGES:-}" ]] || die "set SOURCE_RANGES (for example your public address as 203.0.113.10/32)"
SOURCE_RANGES_YAML="" canonical=""
# read drops a trailing empty field, so an empty entry anywhere is refused before the split.
[[ "$SOURCE_RANGES" != ,* && "$SOURCE_RANGES" != *, && "$SOURCE_RANGES" != *,,* ]] ||
  die "SOURCE_RANGES '$SOURCE_RANGES' has an empty entry"
IFS=, read -r -a ranges <<<"$SOURCE_RANGES"
for r in "${ranges[@]}"; do
  [[ "$r" =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})/32$ ]] ||
    die "SOURCE_RANGES entry '$r' is not one IPv4 address as a /32, such as 203.0.113.10/32"
  ip=""
  for o in "${BASH_REMATCH[@]:1:4}"; do
    (( 10#$o <= 255 )) || die "SOURCE_RANGES entry '$r' is not an IPv4 address"
    ip+="${ip:+.}$((10#$o))"
  done
  [[ "$ip" != 0.0.0.0 ]] || die "SOURCE_RANGES entry '$r' is not an address"
  SOURCE_RANGES_YAML+="${SOURCE_RANGES_YAML:+, }\"$ip/32\""; canonical+="${canonical:+,}$ip/32"
done
SOURCE_RANGES="$canonical"
export SOURCE_RANGES_YAML
preflight
require_namespace
[[ "$(sandbox_mode)" != Suspended ]] ||
  die "Sandbox $SANDBOX is suspended and has no pod for the load balancer to reach; run resume.sh first"
SVC="$SANDBOX-ssh-public"

# The hosted zone and the name are checked before anything is created, so a refusal leaves nothing behind.
ZONE_ID="" ZONE_NAME="" ADDRESS=""
if [[ -n "${CREATE_ZONE:-}" ]]; then
  ZONE_NAME="${CREATE_ZONE%.}"
  ZONE_ID="$(aws route53 list-hosted-zones-by-name --dns-name "$ZONE_NAME." \
    --query "HostedZones[?Name=='$ZONE_NAME.' && Config.PrivateZone==\`false\`].Id | [0]" --output text)" ||
    die "could not look up hosted zone $ZONE_NAME"
  if [[ "$ZONE_ID" == None ]]; then
    ZONE_ID=""   # step 2 creates it
  else
    require_mark "hosted zone $ZONE_NAME" "$(aws route53 list-tags-for-resource --resource-type hostedzone \
      --resource-id "${ZONE_ID##*/}" --query "ResourceTagSet.Tags[?Key=='ManagedBy'].Value | [0]" --output text)"
  fi
elif [[ -n "${HOSTED_ZONE_ID:-}" ]]; then
  ZONE_ID="$HOSTED_ZONE_ID"
  zone="$(aws route53 get-hosted-zone --id "$ZONE_ID" --query '[HostedZone.Name, HostedZone.Config.PrivateZone]' --output text)" ||
    die "could not read hosted zone $ZONE_ID"
  read -r ZONE_NAME private <<<"$zone"
  [[ "$private" == False ]] || die "hosted zone $ZONE_ID is a private zone; Rex for iOS needs a public name"
  ZONE_NAME="${ZONE_NAME%.}"
elif [[ -n "${HOSTED_ZONE_NAME:-}" ]]; then
  ZONE_NAME="${HOSTED_ZONE_NAME%.}"
  ZONE_ID="$(aws route53 list-hosted-zones-by-name --dns-name "$ZONE_NAME." \
    --query "HostedZones[?Name=='$ZONE_NAME.' && Config.PrivateZone==\`false\`].Id | [0]" --output text)" ||
    die "could not look up hosted zone $ZONE_NAME"
  [[ "$ZONE_ID" != None ]] || die "no public hosted zone named $ZONE_NAME in this account"
fi
if [[ -n "$ZONE_NAME" ]]; then
  ADDRESS="${RECORD_NAME:-rex-$DEVELOPER.$ZONE_NAME}"
  [[ "$ADDRESS" == *".$ZONE_NAME" ]] || die "RECORD_NAME must be inside $ZONE_NAME"
fi
if [[ -n "$ZONE_ID" ]]; then
  existing="$(aws route53 list-resource-record-sets --hosted-zone-id "$ZONE_ID" --start-record-name "$ADDRESS." \
    --max-items 1 --query "length(ResourceRecordSets[?Name=='$ADDRESS.'])" --output text)" ||
    die "could not read the records of hosted zone $ZONE_ID"
  # A name that already exists is changed only when an earlier run of expose.sh recorded it as its own,
  # and it still points at the load balancer that run recorded: a record changed since is left alone.
  if [[ "$existing" != 0 ]]; then
    [[ "$(state_get EXPOSE_RECORD)" == "$ADDRESS" && "$(state_get EXPOSE_ZONE_ID)" == "${ZONE_ID##*/}" ]] ||
      die "$ADDRESS already exists in the zone and expose.sh did not create it; not changing it (set RECORD_NAME to another name)"
    target="$(aws route53 list-resource-record-sets --hosted-zone-id "$ZONE_ID" --start-record-name "$ADDRESS." \
      --max-items 1 --query "ResourceRecordSets[?Name=='$ADDRESS.' && Type=='A'] | [0].AliasTarget.DNSName" --output text)" ||
      die "could not read record $ADDRESS"
    # DNS names compare without case, a trailing dot or the dualstack. label, on both sides.
    norm() { local n="${1%.}"; n="${n,,}"; printf '%s' "${n#dualstack.}"; }
    recorded="$(state_get EXPOSE_NLB_DNS)"
    [[ -n "$recorded" && "$(norm "$target")" == "$(norm "$recorded")" ]] ||
      die "$ADDRESS now points at '$target', not the load balancer expose.sh recorded ('$recorded'); not changing it"
  fi
fi

say "1/3 the Network Load Balancer"
if kc_present service "$SVC" -n "$NAMESPACE"; then
  kc -n "$NAMESPACE" patch service "$SVC" --type=merge \
    -p "{\"spec\":{\"loadBalancerSourceRanges\":[$SOURCE_RANGES_YAML]}}" >/dev/null
  echo "  Service $SVC exists; source ranges set to $SOURCE_RANGES"
else
  render "$SAMPLE_DIR/deploy/ssh-nlb.yaml" | kc create -f -
fi
for _ in $(seq 1 90); do
  NLB_DNS="$(kc -n "$NAMESPACE" get service "$SVC" -o jsonpath='{.status.loadBalancer.ingress[0].hostname}')"
  [[ -n "$NLB_DNS" ]] && break; sleep 10
done
[[ -n "$NLB_DNS" ]] || die "the load balancer has no address after 15 minutes"
lb="$(aws elbv2 describe-load-balancers --query "LoadBalancers[?DNSName=='$NLB_DNS'] | [0]" --output json)"
LB_ARN="$(jq -r .LoadBalancerArn <<<"$lb")"; LB_ZONE="$(jq -r .CanonicalHostedZoneId <<<"$lb")"
require_mark "load balancer $NLB_DNS" "$(aws elbv2 describe-tags --resource-arns "$LB_ARN" \
  --query "TagDescriptions[0].Tags[?Key=='ManagedBy'].Value | [0]" --output text)"
echo "  $NLB_DNS"
for _ in $(seq 1 60); do
  st="$(aws elbv2 describe-load-balancers --load-balancer-arns "$LB_ARN" --query 'LoadBalancers[0].State.Code' --output text)"
  [[ "$st" == active ]] && break; sleep 10
done
echo "  state: $st"
echo "  inbound rules of its security group:"
for sg in $(jq -r '.SecurityGroups[]?' <<<"$lb"); do
  aws ec2 describe-security-group-rules --filters "Name=group-id,Values=$sg" \
    --query 'SecurityGroupRules[?IsEgress==`false`].[IpProtocol,FromPort,ToPort,CidrIpv4,Description]' --output text | sed 's/^/    /'
done

say "2/3 the hosted zone"
if [[ -n "${CREATE_ZONE:-}" ]]; then
  if [[ -z "$ZONE_ID" ]]; then
    ZONE_ID="$(aws route53 create-hosted-zone --name "$ZONE_NAME" --caller-reference "rex-$(date +%s)" \
      --hosted-zone-config Comment="rex blueprint" --query HostedZone.Id --output text)"
    aws route53 change-tags-for-resource --resource-type hostedzone --resource-id "${ZONE_ID##*/}" \
      --add-tags Key=ManagedBy,Value="$SAMPLE" Key=auto-delete,Value=no
    echo "  created hosted zone $ZONE_NAME. Delegate the domain to these name servers at your registrar:"
    aws route53 get-hosted-zone --id "$ZONE_ID" --query 'DelegationSet.NameServers' --output text | tr '\t' '\n' | sed 's/^/    /'
  else
    echo "  reusing hosted zone $ZONE_NAME, which expose.sh created"
  fi
  state_put EXPOSE_CREATED_ZONE "${ZONE_ID##*/}"
fi

say "3/3 the address"
if [[ -z "$ZONE_ID" ]]; then
  ADDRESS="$NLB_DNS"
  echo "  no hosted zone given: use the load balancer's own name"
else
  jq -n --arg n "$ADDRESS." --arg z "$LB_ZONE" --arg d "$NLB_DNS." \
    '{Comment: "rex blueprint", Changes: [{Action: "UPSERT", ResourceRecordSet: {Name: $n, Type: "A",
      AliasTarget: {HostedZoneId: $z, DNSName: $d, EvaluateTargetHealth: false}}}]}' >"$TMP_DIR/r53-upsert.json"
  change="$(aws route53 change-resource-record-sets --hosted-zone-id "$ZONE_ID" \
    --change-batch "file://$TMP_DIR/r53-upsert.json" --query ChangeInfo.Id --output text)"
  aws route53 wait resource-record-sets-changed --id "$change"
  state_put EXPOSE_ZONE_ID "${ZONE_ID##*/}"; state_put EXPOSE_RECORD "$ADDRESS"; state_put EXPOSE_LB_ZONE "$LB_ZONE"
  state_put EXPOSE_NLB_DNS "$NLB_DNS"
  echo "  $ADDRESS -> $NLB_DNS"
fi
echo
echo "In Rex for iOS (or Rex for Mac), add the host ssh://rex1@$ADDRESS"
echo "Only $SOURCE_RANGES can open a connection to port 22; sshd accepts only the developer's key."
