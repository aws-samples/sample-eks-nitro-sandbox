#!/usr/bin/env bash
# ExternalDNS, as the optional SSH name needs it. Sourced by expose.sh and clean.sh, never run. Needs
# common.sh (load_env sets EDNS_ROLE). ExternalDNS is a shared install: this file reads it and never
# changes one that is not this blueprint's. Only the EKS add-on external-dns is used: when the add-on is
# absent and ExternalDNS is installed some other way, expose.sh stops.
EDNS_ADDON_VERSION=v0.24.0-eksbuild.2
EDNS_NAMESPACE=external-dns
# The add-on's configuration keys this check knows. Any other key (extraArgs, excludeDomains, registry,
# namespaced, txtPrefix, ...) can change what the add-on does in ways the check does not read, so it stops.
EDNS_KNOWN_KEYS='["domainFilters","txtOwnerId","policy","sources","managedRecordTypes","interval","logLevel","logFormat","resources","nodeSelector","tolerations","affinity","priorityClassName","podLabels","podAnnotations"]'

# external_dns_check <host name>: stops unless the external-dns add-on is installed with what the blueprint
# needs. Sets EDNS_OWNER to its txtOwnerId. Needs: policy sync (the add-on's catalog default is
# upsert-only, which leaves the record behind), a domain filter that covers <host name>, record type A
# only (the NLB is IPv4 only), the Service source, and an owner id, which the name check reads.
external_dns_check() {
  local host="$1" addon cfg policy filters types owner extra found=0 f
  addon="$(aws eks list-addons --cluster-name "$CLUSTER_NAME" --query "addons[?@=='external-dns'] | [0]" --output text)" ||
    die "could not list the add-ons of $CLUSTER_NAME"
  if [[ "$addon" != external-dns ]]; then
    local deploys
    deploys="$(kc get deployment -A -l app.kubernetes.io/name=external-dns -o json)" || die "could not look for an ExternalDNS install"
    if [[ "$(jq '.items | length' <<<"$deploys")" == 0 ]]; then
      die "ExternalDNS is not installed on $CLUSTER_NAME. This blueprint does not install a shared controller. Install the external-dns add-on once, with the steps on the page (Optional: an address for Rex for iOS), then run this again."
    fi
    # The args of each install, so its owner can see what it is set to; this blueprint does not use it.
    jq -r '.items[] | "  \(.metadata.namespace)/\(.metadata.name): \([.spec.template.spec.containers[] | ((.command // []) + (.args // []))[]
      | select(test("^--(policy|domain-filter|txt-owner-id|managed-record-types|source)"))] | join(" "))"' <<<"$deploys" >&2
    die "ExternalDNS is installed on $CLUSTER_NAME, but not as the EKS add-on external-dns (above: its --policy, --domain-filter and --txt-owner-id). This blueprint uses only the add-on, and does not change or add to another install. Use scripts/connect.sh (kubectl port-forward) instead, or ask the install's owner."
  fi
  cfg="$(aws eks describe-addon --cluster-name "$CLUSTER_NAME" --addon-name external-dns --query addon.configurationValues --output text)" ||
    die "could not read the external-dns add-on"
  [[ "$cfg" != None && -n "$cfg" ]] || cfg='{}'
  jq -e 'type == "object"' <<<"$cfg" >/dev/null 2>&1 ||
    die "the external-dns add-on's configuration is not JSON this script can read; it does not change it. Use scripts/connect.sh instead."
  policy="$(jq -r '.policy // "upsert-only"' <<<"$cfg")"
  filters="$(jq -r '(.domainFilters // []) | join(",")' <<<"$cfg")"
  types="$(jq -r '(.managedRecordTypes // ["A","AAAA","CNAME"]) | join(",")' <<<"$cfg")"
  owner="$(jq -r '.txtOwnerId // "" | gsub("^\\s+|\\s+$"; "")' <<<"$cfg")"
  extra="$(jq -r --argjson k "$EDNS_KNOWN_KEYS" '[keys[] | select(. as $x | $k | index($x) | not)] | join(",")' <<<"$cfg")"
  jq -e '(.sources // ["service","ingress"]) | index("service")' <<<"$cfg" >/dev/null || policy="$policy (sources has no service)"
  while read -r f; do
    f="${f#.}"; f="${f%.}"
    [[ -n "$f" && ( "$host" == "$f" || "$host" == *".$f" ) ]] && found=1
  done < <(jq -r '(.domainFilters // [])[]' <<<"$cfg")
  if [[ "$policy" != sync || "$types" != A || -z "$owner" || $found == 0 || -n "$extra" ]]; then
    die "the external-dns add-on of $CLUSTER_NAME has policy=$policy, domainFilters=${filters:-none}, managedRecordTypes=$types, txtOwnerId=${owner:-none}${extra:+, other settings: $extra}. The public address needs policy=sync, a domain filter that covers $host, managedRecordTypes=A, a txtOwnerId and no other settings that change what it manages. It is shared by other workloads, so this script does not change it. Ask its owner to update it, or use scripts/connect.sh (kubectl port-forward) instead."
  fi
  EDNS_OWNER="$owner"
  echo "  ExternalDNS: the external-dns add-on of $CLUSTER_NAME, policy=$policy, domainFilters=$filters, managedRecordTypes=$types, txtOwnerId=$owner (read, not changed)"
}

# dns_name_check <zone id> <host name> <owner id> <namespace/service>: stops when the name already exists in
# the zone and its ownership record does not name this ExternalDNS and this Service. ExternalDNS would skip
# a name it does not own without a word, and a name another Service owns points at that Service's load balancer.
dns_name_check() {
  local zone="$1" name="$2" owner="$3" svc="$4" recs n
  recs="$(aws route53 list-resource-record-sets --hosted-zone-id "$zone" --output json)" ||
    die "could not read the records of hosted zone $zone"
  n="$(jq --arg n "$name." '[.ResourceRecordSets[] | select(.Name == $n and .Type != "TXT")] | length' <<<"$recs")"
  [[ "$n" == 0 ]] && { echo "  $name does not exist in the zone yet"; return 0; }
  jq -e --arg n "$name." --arg a "a-$name." '[.ResourceRecordSets[] | select(.Name == $n and .Type != "TXT" and .Type != "A")] | length == 0' <<<"$recs" >/dev/null ||
    die "$name already exists in hosted zone $zone with a record that is not an A record (NS, AAAA, CNAME, ...). Use another DEVELOPER name, or remove the record if it is yours."
  jq -e --arg n "a-$name." --arg o "external-dns/owner=$owner," --arg r "external-dns/resource=service/$svc\"" '
    [.ResourceRecordSets[] | select(.Name == $n and .Type == "TXT") | .ResourceRecords[].Value
     | select(contains($o) and endswith($r))] | length > 0' <<<"$recs" >/dev/null ||
    die "$name already exists in hosted zone $zone and its ownership record does not name ExternalDNS owner $owner and Service $svc. ExternalDNS would skip it without a message, or it points at another load balancer. Use another DEVELOPER name, or remove the record if it is yours."
  echo "  $name exists and is owned by $owner for Service $svc"
}

# external_dns_down: removes the add-on, then its Pod Identity association and role, only when the add-on
# carries the ManagedBy=rex mark, its sources are ones this function can scan, and nothing it reads from
# (Services with its annotations, Ingresses when it reads them, DNSEndpoints) is left on the cluster. An add-on without
# the mark is somebody else's and stays, with its association and role. Returns non-zero when something
# could not be removed or checked.
external_dns_down() {
  local mark assoc arn role_mark found gone=0 users
  if aws_exists ResourceNotFoundException eks describe-addon --cluster-name "$CLUSTER_NAME" --addon-name external-dns \
      --query 'addon.tags.ManagedBy' --output text >"$TMP_DIR/edns-mark.txt"; then
    mark="$(cat "$TMP_DIR/edns-mark.txt")"
  else
    # An interrupted earlier clean up can leave the association and role after the add-on is gone. They are
    # not deleted here (something else may use them), but the clean up says so instead of reporting gone.
    # Only what carries this blueprint's marks counts: another install's association or role is not ours to report.
    local left=()
    assoc="$(aws eks list-pod-identity-associations --cluster-name "$CLUSTER_NAME" --namespace "$EDNS_NAMESPACE" \
      --service-account external-dns --query 'associations[0].associationId' --output text)" || { skip "could not list the external-dns association"; return 1; }
    if [[ "$assoc" != None ]]; then
      found="$(aws eks describe-pod-identity-association --cluster-name "$CLUSTER_NAME" --association-id "$assoc" \
        --query '[association.roleArn, association.tags.ManagedBy]' --output text)" || { skip "could not read association $assoc"; return 1; }
      [[ "$found" != "arn:aws:iam::$ACCOUNT_ID:role/$EDNS_ROLE"$'\t'"$SAMPLE" ]] || left+=("Pod Identity association $assoc")
    fi
    if aws_exists NoSuchEntity iam get-role --role-name "$EDNS_ROLE" --output json >"$TMP_DIR/edns-role.json"; then
      [[ "$(jq -r '.Role.Tags[]? | select(.Key=="ManagedBy") | .Value' "$TMP_DIR/edns-role.json")" != "$SAMPLE" ]] || left+=("role $EDNS_ROLE")
    fi
    if [[ ${#left[@]} -gt 0 ]]; then
      skip "the external-dns add-on is gone, but this blueprint's $(printf '%s and ' "${left[@]}" | sed 's/ and $//') still exist (an interrupted clean up); remove them by hand when nothing else uses them"
      return 1
    fi
    echo "  no external-dns add-on"; return 0
  fi
  [[ "$mark" == "$SAMPLE" ]] ||
    { echo "  the external-dns add-on is not marked ManagedBy=$SAMPLE; it stays, with its association and role (the page says how to remove it)"; return 0; }
  # Anything on the cluster ExternalDNS may be making names for. Only the sources scanned here are allowed;
  # a source such as gateway-httproute keeps the add-on.
  local cfg svcs ings="" eps=""
  cfg="$(aws eks describe-addon --cluster-name "$CLUSTER_NAME" --addon-name external-dns --query addon.configurationValues --output text)" ||
    { skip "could not read the external-dns add-on's configuration; it stays"; return 1; }
  [[ "$cfg" != None && -n "$cfg" ]] || cfg='{}'
  jq -e '((.sources // ["service","ingress"]) - ["service","ingress","crd"]) == []' <<<"$cfg" >/dev/null 2>&1 ||
    { skip "the external-dns add-on's configuration is not JSON with sources this clean up can check for users (service, ingress, crd); it stays, with its association and role"; return 1; }
  svcs="$(kc get services -A -o json | jq -r '[.items[] | select((.metadata.annotations // {}) | has("external-dns.alpha.kubernetes.io/hostname") or has("external-dns.alpha.kubernetes.io/internal-hostname"))
    | "service \(.metadata.namespace)/\(.metadata.name)"] | join(" ")')" || { skip "could not list the Services that use ExternalDNS; the add-on stays"; return 1; }
  if jq -e '(.sources // ["service","ingress"]) | index("ingress")' <<<"$cfg" >/dev/null; then
    ings="$(kc get ingress -A -o json | jq -r '[.items[] | "ingress \(.metadata.namespace)/\(.metadata.name)"] | join(" ")')" ||
      { skip "could not list the Ingresses; the add-on stays"; return 1; }
  fi
  if kc_present crd dnsendpoints.externaldns.k8s.io; then
    eps="$(kc get dnsendpoints.externaldns.k8s.io -A -o json | jq -r '[.items[] | "dnsendpoint \(.metadata.namespace)/\(.metadata.name)"] | join(" ")')" ||
      { skip "could not list the DNSEndpoints; the add-on stays"; return 1; }
  fi
  users="$svcs${ings:+ $ings}${eps:+ $eps}"; users="${users# }"
  [[ -z "$users" ]] || { skip "the external-dns add-on is still asked for names by $users; it stays, with its association and role"; return 1; }
  aws eks delete-addon --cluster-name "$CLUSTER_NAME" --addon-name external-dns >/dev/null || { skip "external-dns add-on"; return 1; }
  for _ in $(seq 1 60); do
    aws_exists ResourceNotFoundException eks describe-addon --cluster-name "$CLUSTER_NAME" --addon-name external-dns >/dev/null || { gone=1; break; }
    sleep 5
  done
  [[ $gone == 1 ]] || { skip "the external-dns add-on is still there after five minutes; its association and role stay"; return 1; }
  echo "  deleted the external-dns add-on this blueprint installed"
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
      skip "association $assoc ($arn) is not this blueprint's; it and role $EDNS_ROLE stay"; return 1
    fi
  fi
  if aws_exists NoSuchEntity iam get-role --role-name "$EDNS_ROLE" --output json >"$TMP_DIR/edns-role.json"; then
    role_mark="$(jq -r '.Role.Tags[]? | select(.Key=="ManagedBy") | .Value' "$TMP_DIR/edns-role.json")"
    if [[ "$role_mark" == "$SAMPLE" ]]; then
      aws iam delete-role-policy --role-name "$EDNS_ROLE" --policy-name external-dns || { skip "the policy of role $EDNS_ROLE"; return 1; }
      aws iam delete-role --role-name "$EDNS_ROLE" && echo "  deleted role $EDNS_ROLE" || { skip "role $EDNS_ROLE"; return 1; }
    else
      skip "role $EDNS_ROLE is not marked ManagedBy=$SAMPLE"; return 1
    fi
  fi
}
