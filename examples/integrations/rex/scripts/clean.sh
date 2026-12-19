#!/usr/bin/env bash
# Remove everything setup.sh and expose.sh created, the developer's files on S3 Files included. Touches
# only what carries the ManagedBy=rex mark, or lives in the namespace that carries the label. The resources
# with one name per account (the Bedrock role, the web search gateway and roles, the ECR repository, the S3 Files
# file system, bucket and role) are deleted only when no other install uses them (shared_use in common.sh). Leaves
# the shared installs (agent-sandbox, the Amazon EFS CSI driver, an ExternalDNS that is not marked) as they are. Exits non-zero when it
# skipped something or could not check it.
set -uo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/common.sh"
source "$(dirname "${BASH_SOURCE[0]}")/s3files.sh"
source "$(dirname "${BASH_SOURCE[0]}")/external-dns.sh"
source "$(dirname "${BASH_SOURCE[0]}")/websearch.sh"
load_env
require_helm4
preflight || exit 1
rc=0
# What still uses the account-wide resources outside this namespace (SHARED_WHY, empty when nothing does).
shared_use

say "1/8 the optional NLB, and the records ExternalDNS made for it"
# Every developer that expose.sh exposed, not only the one in .env.
for d in $(sed -n 's/^EXPOSE_DOMAIN_\(.*\)=.\{1,\}$/\1/p' "$STATE_FILE" 2>/dev/null | sort -u); do
  DEVELOPER="$d" bash "$SAMPLE_DIR/scripts/unexpose.sh" || rc=1
done

say "2/8 the releases, then anything left with the mark, then the namespace"
label="$(ns_label "$NAMESPACE")"
case "$label" in
  ABSENT) echo "  namespace $NAMESPACE is already gone" ;;
  "$SAMPLE")
    # The developers first, then the platform, so the gateway's controller does not make its Service again.
    rels="$(hm list --output json)" || { skip "could not list the Helm releases of $NAMESPACE"; rels="[]"; rc=1; }
    for r in $(jq -r '.[] | select(.chart | startswith("rex-developer-")) | .name' <<<"$rels"); do
      hm uninstall "$r" --wait --timeout 5m || { skip "release $r"; rc=1; }
    done
    for r in $(jq -r --arg p "$PLATFORM_RELEASE" '.[] | select(.name == $p and (.chart | startswith("rex-platform-"))) | .name' <<<"$rels"); do
      hm uninstall "$r" --wait --timeout 5m || { skip "release $r"; rc=1; }
    done
    # Whatever carries the mark and no release owns (the NLB expose.sh made, a Sandbox from an older version).
    for kind in sandboxes.agents.x-k8s.io agentgatewaymodels.agentgateway.dev gateways.gateway.networking.k8s.io \
        agentgatewaybackends.agentgateway.dev httproutes.gateway.networking.k8s.io agentgatewayparameters.agentgateway.dev services configmaps serviceaccounts persistentvolumeclaims; do
      [[ "$kind" != *.* ]] || kc_present crd "$kind" || continue
      kc -n "$NAMESPACE" delete "$kind" -l app.kubernetes.io/part-of="$SAMPLE" --wait=true --timeout=300s >/dev/null ||
        { skip "$kind in $NAMESPACE"; rc=1; }
    done
    kc delete namespace "$NAMESPACE" --wait=true --timeout=300s || { skip "namespace $NAMESPACE"; rc=1; } ;;
  *) skip "namespace $NAMESPACE is not labelled app.kubernetes.io/part-of=$SAMPLE"; rc=1 ;;
esac

say "3/8 the developers' volumes"
# PersistentVolumes are cluster-scoped: a uninstall removes them, and one left over (an interrupted
# run) is deleted here, by its exact name, only when it carries the mark and its claim is in this namespace.
# Only a volume that carries the mark, belongs to a Helm release in this namespace, has the name the
# developer chart gives it, and is claimed in this namespace. Skipped when the namespace is someone else's.
if [[ "$label" == "$SAMPLE" || "$label" == ABSENT ]]; then
  pvs="$(kc get pv -l app.kubernetes.io/part-of="$SAMPLE" -o json)" || { skip "could not list the volumes"; pvs='{"items":[]}'; rc=1; }
  for pv in $(jq -r --arg ns "$NAMESPACE" '.items[] | select(.spec.claimRef.namespace == $ns
      and .metadata.annotations["meta.helm.sh/release-namespace"] == $ns
      and (.metadata.annotations["meta.helm.sh/release-name"] // "") != ""
      and .metadata.name == "rex-\($ns)-\(.metadata.annotations["meta.helm.sh/release-name"])") | .metadata.name' <<<"$pvs"); do
    kc delete pv "$pv" --wait=true --timeout=120s || { skip "volume $pv"; rc=1; }
  done
  # Anything still marked and claimed in this namespace (an older version's volume with no Helm
  # annotations, or a lookup above that failed) is reported, not deleted, and leaves the clean up incomplete.
  if left="$(kc get pv -l app.kubernetes.io/part-of="$SAMPLE" -o json | jq -r --arg ns "$NAMESPACE" \
      '[.items[] | select(.spec.claimRef.namespace == $ns) | .metadata.name] | join(" ")')"; then
    [[ -z "$left" ]] || { skip "volumes $left carry the mark and a claim in $NAMESPACE but are not a release's; left as they are"; rc=1; }
  else
    skip "could not list the volumes again"; rc=1
  fi
fi

say "4/8 the Pod Identity association and the role"
# An association is deleted only when it carries the mark and points at this blueprint's role. When the
# associations cannot be listed or one is left, the role stays too: it may still be in use.
keep_role=0 assoc=""
# The gateway proxy's service account holds the role; the developer's (rex) had it in earlier versions.
for sa in "$GATEWAY" rex; do
  found="$(aws eks list-pod-identity-associations --cluster-name "$CLUSTER_NAME" --namespace "$NAMESPACE" \
    --service-account "$sa" --query 'associations[].associationId' --output text)" ||
    { skip "could not list the Pod Identity associations of $NAMESPACE/$sa; the role stays"; rc=1; keep_role=1; continue; }
  assoc+=" $found"
done
for a in $assoc; do
  if ! found="$(aws eks describe-pod-identity-association --cluster-name "$CLUSTER_NAME" --association-id "$a" \
      --query '[association.roleArn, association.tags.ManagedBy]' --output text)"; then
    skip "could not read association $a"; rc=1; keep_role=1; continue
  fi
  read -r arn mark <<<"$found"
  if [[ "$arn" == "arn:aws:iam::$ACCOUNT_ID:role/$ROLE_NAME" && "$mark" == "$SAMPLE" ]]; then
    aws eks delete-pod-identity-association --cluster-name "$CLUSTER_NAME" --association-id "$a" >/dev/null &&
      echo "  deleted Pod Identity association $a" || { skip "association $a"; rc=1; keep_role=1; }
  else
    skip "association $a points at $arn with ManagedBy=$mark, not this blueprint's; left as it is"; rc=1; keep_role=1
  fi
done
if [[ -n "$SHARED_WHY" ]]; then
  skip "role $ROLE_NAME stays: $SHARED_WHY"; rc=1
elif [[ $keep_role == 1 ]]; then
  skip "role $ROLE_NAME stays while an association may still use it"
elif aws_exists NoSuchEntity iam get-role --role-name "$ROLE_NAME" --output json >"$TMP_DIR/role.json"; then
  if [[ "$(jq -r '.Role.Tags[]? | select(.Key=="ManagedBy") | .Value' "$TMP_DIR/role.json")" == "$SAMPLE" ]]; then
    aws iam delete-role-policy --role-name "$ROLE_NAME" --policy-name bedrock-invoke 2>/dev/null
    aws iam delete-role --role-name "$ROLE_NAME" && echo "  deleted role $ROLE_NAME" || { skip "role $ROLE_NAME"; rc=1; }
  else
    skip "role $ROLE_NAME is not marked ManagedBy=$SAMPLE"; rc=1
  fi
fi

say "5/8 web search: the AgentCore target and gateway, the proxy's association, both roles"
if [[ "$WEB_SEARCH" != on ]]; then
  echo "  WEB_SEARCH=$WEB_SEARCH: the web search gateway, its target and both roles are left as they are; set WEB_SEARCH=on in .env to remove them"
else
  ws_down || rc=1
fi

say "6/8 the ECR repository"
if [[ -n "$SHARED_WHY" ]]; then
  skip "ECR repository $REPOSITORY stays: $SHARED_WHY"; rc=1
elif aws_exists RepositoryNotFoundException ecr describe-repositories --repository-names "$REPOSITORY" \
    --output json >"$TMP_DIR/repo.json"; then
  arn="$(jq -r '.repositories[0].repositoryArn' "$TMP_DIR/repo.json")"
  if [[ "$(aws ecr list-tags-for-resource --resource-arn "$arn" --query "tags[?Key=='ManagedBy'].Value | [0]" --output text)" == "$SAMPLE" ]]; then
    aws ecr delete-repository --repository-name "$REPOSITORY" --force >/dev/null && echo "  deleted ECR repository $REPOSITORY" ||
      { skip "ECR repository $REPOSITORY"; rc=1; }
  else
    skip "ECR repository $REPOSITORY is not marked ManagedBy=$SAMPLE"; rc=1
  fi
fi

say "7/8 ExternalDNS, only when this blueprint installed it"
external_dns_down || rc=1

say "7b/8 the blueprint's own StorageClass, only when it carries its label"
sc_mark="$(kc get storageclass "$OWN_STORAGE_CLASS" --ignore-not-found -o jsonpath='{.metadata.labels.app\.kubernetes\.io/managed-by}')" ||
  { skip "storageclass $OWN_STORAGE_CLASS (could not read it)"; rc=1; sc_mark=SKIP; }
if [[ -z "$sc_mark" ]]; then echo "  storageclass $OWN_STORAGE_CLASS is not present"
elif [[ "$sc_mark" == "$SAMPLE" ]]; then kc delete storageclass "$OWN_STORAGE_CLASS" || { skip "storageclass $OWN_STORAGE_CLASS"; rc=1; }
elif [[ "$sc_mark" != SKIP ]]; then skip "storageclass $OWN_STORAGE_CLASS is not marked $SAMPLE; left as it is"; rc=1; fi

say "8/8 S3 Files: access point, mount targets, file system, security group, role, bucket"
if [[ -n "$SHARED_WHY" ]]; then
  skip "the S3 Files file system, its access points, security group, role and bucket stay: $SHARED_WHY"; rc=1
else
  s3f_down || rc=1
fi
[[ $rc == 0 ]] && { rm -f "$STATE_FILE"; echo; echo "Everything the blueprint created is gone. agent-sandbox and the Amazon EFS CSI driver stay."; }
[[ $rc == 0 ]] || echo "Clean up is incomplete: see the SKIPPED lines above." >&2
exit $rc
