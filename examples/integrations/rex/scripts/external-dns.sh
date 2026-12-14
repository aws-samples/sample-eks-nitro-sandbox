#!/usr/bin/env bash
# ExternalDNS, as the optional SSH name needs it. Sourced by expose.sh and clean.sh, never run. Needs
# common.sh. ExternalDNS is a shared install: this file reads it and never changes one that is not
# this blueprint's (the EKS add-on external-dns, or a Helm install of it).
EDNS_ADDON_VERSION=v0.24.0-eksbuild.2
EDNS_NAMESPACE=external-dns
EDNS_ROLE="${EDNS_ROLE:-rex-external-dns}"

# external_dns_check <domain>: stops unless an ExternalDNS that meets the blueprint's needs is installed.
# Sets EDNS_OWNER to its txtOwnerId. Needs: policy sync (the catalog default, upsert-only, leaves the
# record behind), a domain filter that covers <domain>, record type A only (the NLB is IPv4-only), and
# an owner id, which the name check reads.
external_dns_check() {
  local domain="$1" addon policy filters types owner found="" what f ok
  addon="$(aws eks list-addons --cluster-name "$CLUSTER_NAME" --query "addons[?@=='external-dns'] | [0]" --output text)" ||
    die "could not list the add-ons of $CLUSTER_NAME"
  if [[ "$addon" == external-dns ]]; then
    local cfg
    cfg="$(aws eks describe-addon --cluster-name "$CLUSTER_NAME" --addon-name external-dns --query addon.configurationValues --output text)" ||
      die "could not read the external-dns add-on"
    [[ "$cfg" != None && -n "$cfg" ]] || cfg='{}'
    policy="$(jq -r '.policy // "upsert-only"' <<<"$cfg")"
    filters="$(jq -r '(.domainFilters // []) | join(",")' <<<"$cfg")"
    types="$(jq -r '(.managedRecordTypes // ["A","AAAA","CNAME"]) | join(",")' <<<"$cfg")"
    owner="$(jq -r '.txtOwnerId // ""' <<<"$cfg")"
    jq -e '(.sources // ["service","ingress"]) | index("service")' <<<"$cfg" >/dev/null || policy="$policy (sources has no service)"
    what="the external-dns add-on of $CLUSTER_NAME"
  else
    local deploys args
    deploys="$(kc get deployment -A -l app.kubernetes.io/name=external-dns -o json)" || die "could not look for an ExternalDNS install"
    if [[ "$(jq '.items | length' <<<"$deploys")" == 0 ]]; then
      die "ExternalDNS is not installed on $CLUSTER_NAME. This blueprint does not install a shared controller. Install the external-dns add-on once, with the steps on the page (Optional: an address for Rex for iOS), then run this again."
    fi
    args="$(jq -r '.items[0].spec.template.spec.containers[0].args[]?' <<<"$deploys")"
    policy="$(sed -n 's/^--policy=//p' <<<"$args" | tail -1)"; policy="${policy:-upsert-only}"
    filters="$(sed -n 's/^--domain-filter=//p' <<<"$args" | paste -sd, -)"
    types="$(sed -n 's/^--managed-record-types=//p' <<<"$args" | paste -sd, -)"; types="${types:-A,AAAA,CNAME}"
    owner="$(sed -n 's/^--txt-owner-id=//p' <<<"$args" | tail -1)"
    what="an ExternalDNS Deployment that is not the add-on ($(jq -r '.items[0].metadata.namespace + "/" + .items[0].metadata.name' <<<"$deploys"))"
  fi
  ok=1
  [[ "$policy" == sync ]] || ok=0
  [[ "$types" == A ]] || ok=0
  [[ -n "$owner" ]] || ok=0
  found=0
  IFS=, read -r -a fl <<<"$filters"
  for f in "${fl[@]}"; do f="${f#.}"; f="${f%.}"; [[ "$domain" == "$f" || "$domain" == *".$f" ]] && found=1; done
  [[ $found == 1 ]] || ok=0
  if [[ $ok == 0 ]]; then
    die "$what has policy=$policy, domainFilters=${filters:-none}, managedRecordTypes=$types, txtOwnerId=${owner:-none}. The public address needs policy=sync, a domain filter that covers $domain, managedRecordTypes=A and a txtOwnerId. It is shared by other workloads, so this script does not change it. Ask its owner to update it, or use scripts/connect.sh (kubectl port-forward) instead."
  fi
  EDNS_OWNER="$owner"
  echo "  ExternalDNS: $what, policy=$policy, domainFilters=$filters, managedRecordTypes=$types, txtOwnerId=$owner (read, not changed)"
}

# dns_name_check <zone id> <host name> <owner id>: stops when the name already exists in the zone and its
# ownership record does not name this ExternalDNS. ExternalDNS would skip that name without a word.
dns_name_check() {
  local zone="$1" name="$2" owner="$3" recs n
  recs="$(aws route53 list-resource-record-sets --hosted-zone-id "$zone" --output json)" ||
    die "could not read the records of hosted zone $zone"
  n="$(jq --arg n "$name." '[.ResourceRecordSets[] | select(.Name == $n and (.Type == "A" or .Type == "AAAA" or .Type == "CNAME"))] | length' <<<"$recs")"
  [[ "$n" == 0 ]] && { echo "  $name does not exist in the zone yet"; return 0; }
  jq -e --arg n "a-$name." --arg o "external-dns/owner=$owner," '
    [.ResourceRecordSets[] | select(.Name == $n and .Type == "TXT") | .ResourceRecords[].Value | select(contains($o))] | length > 0' <<<"$recs" >/dev/null ||
    die "$name already exists in hosted zone $zone and its ownership record does not name ExternalDNS owner $owner. ExternalDNS would skip it without a message, so no address would be made. Use another DEVELOPER name, or remove the record if it is yours."
  echo "  $name exists and is owned by $owner"
}

# external_dns_down: removes the add-on, its Pod Identity association and its role, each only when it carries
# the ManagedBy=rex mark. An install that is not marked is somebody else's and stays. Sets rc non-zero
# when something could not be removed.
external_dns_down() {
  local mark assoc arn role_mark
  mark="$(aws eks describe-addon --cluster-name "$CLUSTER_NAME" --addon-name external-dns --query 'addon.tags.ManagedBy' --output text 2>"$TMP_DIR/edns.err")" || {
    if grep -q ResourceNotFoundException "$TMP_DIR/edns.err"; then mark=ABSENT; else cat "$TMP_DIR/edns.err" >&2; skip "could not read the external-dns add-on"; return 1; fi; }
  case "$mark" in
    ABSENT) echo "  no external-dns add-on" ;;
    "$SAMPLE")
      aws eks delete-addon --cluster-name "$CLUSTER_NAME" --addon-name external-dns >/dev/null || { skip "external-dns add-on"; return 1; }
      for _ in $(seq 1 60); do
        aws eks describe-addon --cluster-name "$CLUSTER_NAME" --addon-name external-dns >/dev/null 2>&1 || break; sleep 5
      done
      echo "  deleted the external-dns add-on this blueprint installed" ;;
    *) echo "  the external-dns add-on is not marked ManagedBy=$SAMPLE; it stays (the page says how to remove it)"; return 0 ;;
  esac
  assoc="$(aws eks list-pod-identity-associations --cluster-name "$CLUSTER_NAME" --namespace "$EDNS_NAMESPACE" \
    --service-account external-dns --query 'associations[0].associationId' --output text)" || { skip "could not list the external-dns association"; return 1; }
  if [[ "$assoc" != None ]]; then
    found="$(aws eks describe-pod-identity-association --cluster-name "$CLUSTER_NAME" --association-id "$assoc" \
      --query '[association.roleArn, association.tags.ManagedBy]' --output text)" || { skip "association $assoc"; return 1; }
    read -r arn mark <<<"$found"
    if [[ "$mark" == "$SAMPLE" && "$arn" == "arn:aws:iam::$ACCOUNT_ID:role/$EDNS_ROLE" ]]; then
      aws eks delete-pod-identity-association --cluster-name "$CLUSTER_NAME" --association-id "$assoc" >/dev/null &&
        echo "  deleted Pod Identity association $assoc" || { skip "association $assoc"; return 1; }
    else
      skip "association $assoc is not this blueprint's"; return 1
    fi
  fi
  if aws_exists NoSuchEntity iam get-role --role-name "$EDNS_ROLE" --output json >"$TMP_DIR/edns-role.json"; then
    role_mark="$(jq -r '.Role.Tags[]? | select(.Key=="ManagedBy") | .Value' "$TMP_DIR/edns-role.json")"
    if [[ "$role_mark" == "$SAMPLE" ]]; then
      aws iam delete-role-policy --role-name "$EDNS_ROLE" --policy-name external-dns 2>/dev/null
      aws iam delete-role --role-name "$EDNS_ROLE" && echo "  deleted role $EDNS_ROLE" || { skip "role $EDNS_ROLE"; return 1; }
    else
      skip "role $EDNS_ROLE is not marked ManagedBy=$SAMPLE"; return 1
    fi
  fi
}
