#!/usr/bin/env bash
# Optional: an address Rex for iOS can reach, <developer>.<DOMAIN>. Sets expose.* on the developer's Helm
# release: one internet-facing Network Load Balancer for SSH (port 22 to the pod's 2222) that only
# SOURCE_RANGES can reach, annotated with the host name. The external-dns add-on (a shared install this
# script reads and never changes) makes the record. unexpose.sh removes it again.
#   SOURCE_RANGES   required, comma-separated IPv4 CIDRs from /1 to /32, such as 203.0.113.10/32 (your public address).
#                   A /32 is one address; a wider range admits every address in it, which is your choice.
#                   find your address with: curl -s https://checkip.amazonaws.com (from the network the SSH client uses), add /32;
#                   it can change between networks, so rerun this script with the new address
#   DOMAIN          required, a public hosted zone you own, delegated at your registrar
#   HOSTED_ZONE_ID  required, the id of that zone
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/common.sh"
source "$(dirname "${BASH_SOURCE[0]}")/external-dns.sh"
load_env
require_helm4
# Each entry is an IPv4 CIDR from /1 to /32 (a /32 is one address). 0.0.0.0/0 and 0.0.0.0/32 are refused.
# The chart's schema checks the same, after this has written the list back in canonical form.
[[ -n "${SOURCE_RANGES:-}" ]] || die "set SOURCE_RANGES (for example your public address as 203.0.113.10/32)"
[[ -n "${DOMAIN:-}" && -n "${HOSTED_ZONE_ID:-}" ]] || die "set DOMAIN and HOSTED_ZONE_ID: a public hosted zone you own, delegated at your registrar"
canonical=""
[[ "$SOURCE_RANGES" != ,* && "$SOURCE_RANGES" != *, && "$SOURCE_RANGES" != *,,* ]] || die "SOURCE_RANGES '$SOURCE_RANGES' has an empty entry"
IFS=, read -r -a ranges <<<"$SOURCE_RANGES"
for r in "${ranges[@]}"; do
  [[ "$r" =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})/([0-9]{1,2})$ ]] ||
    die "SOURCE_RANGES entry '$r' is not an IPv4 CIDR such as 203.0.113.10/32 or 203.0.113.0/24"
  prefix="${BASH_REMATCH[5]}"
  (( 10#$prefix >= 1 && 10#$prefix <= 32 )) ||
    die "SOURCE_RANGES entry '$r' has a prefix length outside /1 to /32 (0.0.0.0/0 is refused: it admits the whole internet)"
  ip=""
  for o in "${BASH_REMATCH[@]:1:4}"; do
    (( 10#$o <= 255 )) || die "SOURCE_RANGES entry '$r' is not an IPv4 address"
    ip+="${ip:+.}$((10#$o))"
  done
  [[ "$ip/$((10#$prefix))" != 0.0.0.0/32 ]] || die "SOURCE_RANGES entry '$r' is not an address"
  canonical+="${canonical:+,}$ip/$((10#$prefix))"
done
DOMAIN="${DOMAIN%.}"
HOST="$DEVELOPER.$DOMAIN"
preflight
require_namespace
release_present "$DEVELOPER" || die "release $DEVELOPER is not installed; run start.sh first"
mode="$(sandbox_mode)"
[[ "$mode" != Suspended ]] ||
  die "Sandbox $SANDBOX is suspended and has no pod for the load balancer to reach; run resume.sh first"

say "1/3 checks: the zone, ExternalDNS and the name"
zone="$(aws route53 get-hosted-zone --id "$HOSTED_ZONE_ID" --query '[HostedZone.Name, HostedZone.Config.PrivateZone]' --output text)" ||
  die "could not read hosted zone $HOSTED_ZONE_ID"
read -r zname private <<<"$zone"
[[ "$private" == False && "${zname%.}" == "$DOMAIN" ]] ||
  die "hosted zone $HOSTED_ZONE_ID is '${zname%.}' (private: $private); it must be the public zone of $DOMAIN"
external_dns_check "$HOST"
# A name this release already exposed passes; any other existing name must be owned by this ExternalDNS.
dns_name_check "${HOSTED_ZONE_ID##*/}" "$HOST" "$EDNS_OWNER" "$NAMESPACE/$SANDBOX-ssh-public"

say "2/3 the Network Load Balancer"
prev_dom="$(state_get EXPOSE_DOMAIN_$DEVELOPER)"
prev_rng="$(state_get EXPOSE_RANGES_$DEVELOPER)"
prev_zone="$(state_get EXPOSE_ZONE_ID_$DEVELOPER)"
# Until the upgrade succeeds, whatever stops the script puts the earlier values back in the state file:
# those are what the release still has.
trap 'state_put EXPOSE_DOMAIN_$DEVELOPER "$prev_dom"; state_put EXPOSE_RANGES_$DEVELOPER "$prev_rng"; state_put EXPOSE_ZONE_ID_$DEVELOPER "$prev_zone"' EXIT
state_put EXPOSE_DOMAIN_$DEVELOPER "$DOMAIN"; state_put EXPOSE_RANGES_$DEVELOPER "$canonical"; state_put EXPOSE_ZONE_ID_$DEVELOPER "${HOSTED_ZONE_ID##*/}"
helm_set false || die "helm could not set expose on release $DEVELOPER (above)"
trap - EXIT
SVC="$SANDBOX-ssh-public"
for _ in $(seq 1 90); do
  NLB_DNS="$(kc -n "$NAMESPACE" get service "$SVC" -o jsonpath='{.status.loadBalancer.ingress[0].hostname}' 2>/dev/null || true)"
  [[ -n "$NLB_DNS" ]] && break; sleep 10
done
[[ -n "$NLB_DNS" ]] || die "the load balancer has no address after 15 minutes"
state_put EXPOSE_NLB_DNS_$DEVELOPER "$NLB_DNS"
lb="$(aws elbv2 describe-load-balancers --query "LoadBalancers[?DNSName=='$NLB_DNS'] | [0]" --output json)"
LB_ARN="$(jq -r .LoadBalancerArn <<<"$lb")"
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

say "3/3 the record, made by ExternalDNS"
# The record is done when its alias points at this Service's own load balancer.
want="$(tr '[:upper:]' '[:lower:]' <<<"${NLB_DNS%.}")"
for _ in $(seq 1 60); do
  recs="$(aws route53 list-resource-record-sets --hosted-zone-id "${HOSTED_ZONE_ID##*/}" --output json)" ||
    die "could not read the records of hosted zone $HOSTED_ZONE_ID"
  alias="$(jq -r --arg n "$HOST." '[.ResourceRecordSets[] | select(.Name == $n and .Type == "A") | .AliasTarget.DNSName // ""][0] // ""
    | ascii_downcase | rtrimstr(".") | ltrimstr("dualstack.")' <<<"$recs")"
  [[ "$alias" == "$want" ]] && break; sleep 10
done
[[ "$alias" == "$want" ]] || die "after 10 minutes the record for $HOST does not point at $NLB_DNS; see the ExternalDNS log: kubectl -n $EDNS_NAMESPACE logs deploy/external-dns"
echo "  records for $HOST: $(jq -r --arg n "$HOST." --arg t "a-$HOST." '[.ResourceRecordSets[] | select(.Name == $n or .Name == $t) | "\(.Name) \(.Type)"] | join(", ")' <<<"$recs")"
echo
echo "In Rex for iOS (or Rex for Mac), add the host ssh://rex@$HOST"
echo "The name resolves once the load balancer is active. Only $canonical can open a connection to port 22; sshd accepts only the developer's key."
