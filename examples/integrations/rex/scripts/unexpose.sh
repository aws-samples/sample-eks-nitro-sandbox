#!/usr/bin/env bash
# Remove what expose.sh created: unset expose.* on the developer's release, which removes the NLB Service,
# then wait for the load balancer and for ExternalDNS to remove the record (policy sync), and check the
# zone. The developer's pod keeps running, reachable through connect.sh. Exits non-zero when something
# was left.
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/common.sh"
load_env
require_helm4
preflight
rc=0
domain="$(state_get EXPOSE_DOMAIN_$DEVELOPER)" zone="$(state_get EXPOSE_ZONE_ID_$DEVELOPER)" dns="$(state_get EXPOSE_NLB_DNS_$DEVELOPER)"
# With no record at all in the state file (another checkout, or a deleted state file), the release's own
# values say whether it is exposed.
if ! grep -q "^EXPOSE_DOMAIN_$DEVELOPER=" "$STATE_FILE" 2>/dev/null && [[ "$(ns_label "$NAMESPACE")" == "$SAMPLE" ]] &&
    release_present "$DEVELOPER"; then
  vals="$(hm get values "$DEVELOPER" --output json)" || { skip "could not read release $DEVELOPER's values"; exit 1; }
  [[ "$(jq -r '.expose.enabled // false' <<<"$vals")" != true ]] || domain="$(jq -r '.expose.domain' <<<"$vals")"
fi
if [[ -z "$domain" ]]; then echo "  nothing is exposed (expose.sh has not run, or unexpose.sh already ran)"; exit 0; fi
HOST="$DEVELOPER.$domain"

label="$(ns_label "$NAMESPACE")" || { skip "could not determine whether namespace $NAMESPACE exists"; exit 1; }
if [[ "$label" == "$SAMPLE" ]] && release_present "$DEVELOPER"; then
  # start.sh after a stop makes a new load balancer, so the one to wait for is the Service's own.
  cur="$(kc -n "$NAMESPACE" get service "$SANDBOX-ssh-public" --ignore-not-found -o jsonpath='{.status.loadBalancer.ingress[0].hostname}')" ||
    { skip "could not read Service $SANDBOX-ssh-public"; exit 1; }
  dns="${cur:-$dns}"
  mode="$(sandbox_mode)"
  rng="$(state_get EXPOSE_RANGES_$DEVELOPER)"
  # The exposure goes back into the state file if the upgrade does not happen, whatever stops it.
  trap 'state_put EXPOSE_DOMAIN_$DEVELOPER "$domain"; state_put EXPOSE_RANGES_$DEVELOPER "$rng"' EXIT
  state_put EXPOSE_DOMAIN_$DEVELOPER ""; state_put EXPOSE_RANGES_$DEVELOPER ""
  # The release keeps all its other values (--reuse-values), so this needs no key file and no image.
  hm_upgrade --reuse-values --set expose.enabled=false --set "suspended=$([[ "$mode" == Suspended ]] && echo true || echo false)" >/dev/null ||
    die "helm could not unset expose on release $DEVELOPER (above)"
  trap - EXIT
  for _ in $(seq 1 60); do kc_present service "$SANDBOX-ssh-public" -n "$NAMESPACE" || break; sleep 5; done
  kc_present service "$SANDBOX-ssh-public" -n "$NAMESPACE" && { skip "Service $SANDBOX-ssh-public is still there"; rc=1; }
elif [[ "$label" == ABSENT ]] || { [[ "$label" == "$SAMPLE" ]] && ! release_present "$DEVELOPER"; }; then
  echo "  release $DEVELOPER is not installed; its NLB Service went with it"
  state_put EXPOSE_DOMAIN_$DEVELOPER ""; state_put EXPOSE_RANGES_$DEVELOPER ""
else
  skip "namespace $NAMESPACE is not labelled app.kubernetes.io/part-of=$SAMPLE; its Services are left as they are"; exit 1
fi

if [[ -n "$dns" ]]; then
  for _ in $(seq 1 60); do
    n="$(aws elbv2 describe-load-balancers --output json | jq --arg d "$dns" '[.LoadBalancers[] | select(.DNSName == $d)] | length')" ||
      { skip "could not list the load balancers"; rc=1; break; }
    [[ "$n" == 0 ]] && { echo "  load balancer $dns is gone"; break; }
    sleep 10
  done
  [[ "${n:-1}" == 0 ]] || { skip "load balancer $dns is still there"; rc=1; }
fi

# ExternalDNS removes the records on its next pass (the add-on's interval is a minute by default).
if [[ -z "$zone" ]]; then
  skip "the state file does not say which hosted zone holds $HOST; check that its records are gone"; exit 1
fi
for _ in $(seq 1 30); do
  left="$(aws route53 list-resource-record-sets --hosted-zone-id "$zone" \
    --query "ResourceRecordSets[?Name=='$HOST.' || Name=='a-$HOST.' || Name=='aaaa-$HOST.'].[Name,Type]" --output text)" ||
    { skip "could not read the records of hosted zone $zone"; exit 1; }
  [[ -z "$left" ]] && break; sleep 10
done
if [[ -z "$left" ]]; then
  echo "  no record for $HOST is left in the zone"
else
  skip "records for $HOST are still in the zone: $(tr '\t\n' '  ' <<<"$left"). ExternalDNS removes them only with policy sync; remove them by hand if it runs upsert-only"
  rc=1
fi
exit $rc
