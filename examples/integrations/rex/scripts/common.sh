#!/usr/bin/env bash
# Shared helpers for the scripts in this folder. Sourced, never run.
SAMPLE=rex
SAMPLE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
REPO_ROOT="$(cd "$SAMPLE_DIR/../../.." && pwd)"
TMP_DIR="$REPO_ROOT/tmp/$SAMPLE"
STATE_FILE="$TMP_DIR/state.env"
AGENT_SANDBOX_VERSION=v1.0.10   # the version the page was run with
mkdir -p "$TMP_DIR"

say() { printf '\n== %s\n' "$*"; }
die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }
skip() { printf 'SKIPPED: %s\n' "$*" >&2; }

# EXTRA_TAGS (.env): comma-separated key=value pairs that go on every AWS resource the blueprint makes, next to the fixed
# ManagedBy=rex. Unset gives the default below; set empty for none. The default is the maintainers' own account rule, not a
# requirement of AWS or of the blueprint: replace it with your organization's tags. A key (up to 128) or value (up to 256) is
# letters, digits and _ . : / @ + - (no space, comma or =); a key may not start with aws: or eks: (AWS reserves them), be
# ManagedBy, or repeat; a value is not empty; at most 20 pairs.
# shortcut: no spaces in a tag, because the CLI shorthand and the StorageClass parameters take one unquoted word; upgrade when a reader needs them.
EXTRA_TAGS_DEFAULT=auto-delete=no
# build_tags: checks EXTRA_TAGS and builds the forms each service takes: TAG_PAIRS (k=v, ManagedBy first), TAGS_IAM and
# TAGS_S3F (arrays of arguments for --tags), TAGS_MAP (ManagedBy=rex,k=v), TAGS_EXTRA (the extra pairs only, comma separated),
# TAGS_BUCKET and TAGS_EC2 (the lists inside --tagging TagSet=[...] and --tag-specifications).
build_tags() {
  local item k v lower seen=" " items
  TAG_PAIRS=("ManagedBy=$SAMPLE") TAGS_EXTRA=""
  TAGS_IAM=("Key=ManagedBy,Value=$SAMPLE") TAGS_S3F=("key=ManagedBy,value=$SAMPLE")
  TAGS_MAP="ManagedBy=$SAMPLE" TAGS_BUCKET="{Key=ManagedBy,Value=$SAMPLE}" TAGS_EC2="{Key=ManagedBy,Value=$SAMPLE}"
  [[ -n "$EXTRA_TAGS" ]] || return 0
  [[ "$EXTRA_TAGS" != ,* && "$EXTRA_TAGS" != *, && "$EXTRA_TAGS" != *,,* ]] || die "EXTRA_TAGS '$EXTRA_TAGS' has an empty entry; use key=value,key=value"
  [[ "$EXTRA_TAGS" != *$'\n'* ]] || die "EXTRA_TAGS must be on one line"
  IFS=, read -r -a items <<<"$EXTRA_TAGS"   # an array, so a * in a value is never expanded to file names
  (( ${#items[@]} <= 20 )) || die "EXTRA_TAGS has ${#items[@]} pairs; at most 20 (a resource holds 50 tags, and AWS and the driver add some)"
  for item in "${items[@]}"; do
    [[ "$item" =~ ^([A-Za-z0-9_.:/@+-]{1,128})=([A-Za-z0-9_.:/@+-]{1,256})$ ]] ||
      die "EXTRA_TAGS entry '$item' is not key=value (letters, digits and _ . : / @ + - only; key up to 128, value up to 256 characters)"
    k="${BASH_REMATCH[1]}" v="${BASH_REMATCH[2]}"
    lower="$(printf '%s' "$k" | tr '[:upper:]' '[:lower:]')"
    [[ "$lower" != aws:* && "$lower" != eks:* ]] || die "EXTRA_TAGS key '$k' starts with aws: or eks:, which AWS reserves"
    [[ "$k" != "ManagedBy" ]] || die "EXTRA_TAGS may not set ManagedBy: the blueprint fixes it to $SAMPLE"
    [[ "$seen" != *" $k "* ]] || die "EXTRA_TAGS repeats the key '$k'"
    seen+="$k "
    TAG_PAIRS+=("$k=$v") TAGS_IAM+=("Key=$k,Value=$v") TAGS_S3F+=("key=$k,value=$v")
    TAGS_MAP+=",$k=$v" TAGS_EXTRA+="${TAGS_EXTRA:+,}$k=$v" TAGS_BUCKET+=",{Key=$k,Value=$v}" TAGS_EC2+=",{Key=$k,Value=$v}"
  done
}
# A memory quantity in whole Mi or Gi, in Mi. 10# keeps a leading zero from being read as octal.
to_mi() { local n="${1%[MG]i}"; if [[ "$1" == *Gi ]]; then echo $((10#$n * 1024)); else echo $((10#$n)); fi; }

load_env() {
  # A DEVELOPER given on the command line (DEVELOPER=dev2 ./scripts/setup.sh, or clean.sh for each exposed
  # developer) wins over the one in .env.
  local caller_developer="${DEVELOPER:-}"
  [[ -f "$SAMPLE_DIR/.env" ]] && { set -a; source "$SAMPLE_DIR/.env"; set +a; }
  [[ -z "$caller_developer" ]] || DEVELOPER="$caller_developer"
  : "${CLUSTER_NAME:=sandbox-demo}" "${AWS_REGION:=us-west-2}" "${NAMESPACE:=rex}" "${DEVELOPER:=dev1}"
  : "${DEFAULT_MODEL:=sonnet}" "${CODEX_MODEL:=gpt-5.6-terra}"
  : "${POD_DISK:=10Gi}" "${POD_CACHE_DISK:=20Gi}" "${POD_DOCKER_DISK:=40Gi}"
  : "${POD_CPU:=2}" "${POD_MEMORY:=8Gi}" "${POD_SHM:=2Gi}" "${SSH_PUBLIC_KEY_FILE:=$HOME/.ssh/id_ed25519.pub}"
  : "${EXTRA_TAGS=$EXTRA_TAGS_DEFAULT}"
  : "${ROLE_NAME:=rex-bedrock}" "${REPOSITORY:=rex}" "${EDNS_ROLE:=rex-external-dns-$CLUSTER_NAME}" "${WEB_SEARCH:=on}"
  [[ "$WEB_SEARCH" =~ ^(on|off)$ ]] || die "WEB_SEARCH '$WEB_SEARCH' is not on or off"
  [[ -z "${MODEL_ID:-}" ]] ||
    die "MODEL_ID is no longer used: the gateway maps model names (charts/rex-platform/values.yaml); set DEFAULT_MODEL to opus, sonnet or haiku"
  # The same rule as the developer chart's schema, so a bad name stops before anything is created.
  [[ "$DEVELOPER" =~ ^[a-z]([a-z0-9-]{0,20}[a-z0-9])?$ ]] ||
    die "DEVELOPER '$DEVELOPER' must be lower case letters, digits and dashes, start with a letter, 22 characters at most"
  # Names whose objects would share a name with another object of the blueprint: the platform's release
  # (rex-platform), the gateway's objects (rex-gateway), and another developer's Services and ConfigMap
  # (rex-<name>-ssh, -ssh-public, -ssh-keys). The same rule is in the chart's schema.
  [[ ! "$DEVELOPER" =~ ^(rex-platform|gateway)$ && ! "$DEVELOPER" =~ -ssh(-public|-keys)?$ ]] ||
    die "DEVELOPER '$DEVELOPER' would share object names with the platform or another developer (rex-platform, gateway, or a name ending in -ssh, -ssh-public or -ssh-keys); choose another"
  # These values are written into the pod's manifest (and from there into sshd's configuration), so
  # each is held to the characters its kind of value uses.
  [[ "$NAMESPACE" =~ ^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$ ]] || die "NAMESPACE '$NAMESPACE' is not a Kubernetes namespace name"
  [[ "$AWS_REGION" =~ ^[a-z]{2}(-[a-z]+)+-[0-9]$ ]] || die "AWS_REGION '$AWS_REGION' is not a Region name"
  # The CLIs ask the gateway for these names, so each must be one the gateway serves (charts/rex-platform/values.yaml).
  [[ "$DEFAULT_MODEL" =~ ^(opus|sonnet|haiku)$ ]] || die "DEFAULT_MODEL '$DEFAULT_MODEL' is not opus, sonnet or haiku"
  # Whether the gateway serves these names is checked against its objects (models_ok).
  [[ "$CODEX_MODEL" =~ ^[a-z0-9][a-z0-9.-]*$ ]] || die "CODEX_MODEL '$CODEX_MODEL' is not a model name, such as gpt-5.6-terra"
  [[ "$POD_CPU" =~ ^[0-9]+(m|\.[0-9]+)?$ ]] || die "POD_CPU '$POD_CPU' is not a CPU quantity such as 4 or 2500m"
  [[ "$POD_MEMORY" =~ ^[0-9]+(Mi|Gi)$ ]] || die "POD_MEMORY '$POD_MEMORY' is not a memory quantity such as 8Gi"
  # /dev/shm is memory: the same rule as the chart's schema, and at most half of the pod's memory, which it is counted in
  # (a full one left more than that would leave the processes too little, and the container is OOM-killed).
  [[ "$POD_SHM" =~ ^[1-9][0-9]{0,6}(Mi|Gi)$ ]] || die "POD_SHM '$POD_SHM' is not a size in whole Mi or Gi, such as 2Gi"
  (( $(to_mi "$POD_SHM") * 2 <= $(to_mi "$POD_MEMORY") )) ||
    die "POD_SHM '$POD_SHM' is more than half of POD_MEMORY '$POD_MEMORY'; /dev/shm is memory, and a full one would leave the processes too little"
  # The same rule as the chart's schema: whole numbers of Gi or Ti.
  local disk
  for disk in POD_DISK POD_CACHE_DISK POD_DOCKER_DISK; do
    [[ "${!disk}" =~ ^[1-9][0-9]*(Gi|Ti)$ ]] || die "$disk '${!disk}' is not a size in whole Gi or Ti, such as 40Gi"
  done
  build_tags
  export CLUSTER_NAME AWS_REGION AWS_DEFAULT_REGION="$AWS_REGION" NAMESPACE DEVELOPER
  SANDBOX="rex-$DEVELOPER"; PV="rex-$NAMESPACE-$DEVELOPER"
  # The blueprint's gateway: its Gateway, and the Deployment, Service and ServiceAccount the controller
  # makes for it, are all named GATEWAY. Only its service account gets the Bedrock role.
  GATEWAY=rex-gateway
  GATEWAY_URL="http://$GATEWAY.$NAMESPACE.svc.cluster.local"
}

# The shared installs the gateway needs, at the versions the page was run with. They are read, never
# changed; a missing one stops the script with the reader's step.
GATEWAY_API_VERSION=v1.7.0
AGENTGATEWAY_VERSION=v1.8.1
check_gateway_installs() {
  local missing="" crd
  for crd in gateways.gateway.networking.k8s.io gatewayclasses.gateway.networking.k8s.io; do
    kc_present crd "$crd" || missing+=" the Gateway API CRDs ($crd)"
  done
  for crd in agentgatewaymodels.agentgateway.dev agentgatewayparameters.agentgateway.dev; do
    kc_present crd "$crd" || missing+=" the agentgateway CRDs ($crd)"
  done
  if [[ -z "$missing" ]]; then
    kc_present gatewayclass agentgateway || missing+=" the agentgateway GatewayClass"
  fi
  if [[ -z "$missing" ]]; then
    local ready
    if kc_present deployment agentgateway -n agentgateway-system; then
      ready="$(kc -n agentgateway-system get deployment agentgateway -o jsonpath='{.status.readyReplicas}')" ||
        die "could not determine whether the agentgateway controller in agentgateway-system is ready"
      [[ "${ready:-0}" =~ ^[0-9]+$ && "${ready:-0}" -ge 1 ]] || missing+=" a ready agentgateway controller in agentgateway-system"
    else
      missing+=" the agentgateway controller in agentgateway-system"
    fi
  fi
  [[ -z "$missing" ]] || die "missing:$missing. This blueprint does not install shared controllers. Install them once, then run this again:
  kubectl apply --server-side -f https://github.com/kubernetes-sigs/gateway-api/releases/download/$GATEWAY_API_VERSION/standard-install.yaml
  helm upgrade -i agentgateway-crds oci://cr.agentgateway.dev/charts/agentgateway-crds --version $AGENTGATEWAY_VERSION --namespace agentgateway-system --create-namespace
  helm upgrade -i agentgateway oci://cr.agentgateway.dev/charts/agentgateway --version $AGENTGATEWAY_VERSION --namespace agentgateway-system --wait"
  echo "  Gateway API CRDs, agentgateway controller and GatewayClass agentgateway (read, not changed)"
}

# Every kubectl call names its context, so a context another session switches to is never used.
kc() { kubectl --context "$KUBE_CONTEXT" "$@"; }

# Check the account, and that the context points at the cluster the variables name. Every script runs
# this; clean.sh and unexpose.sh need nothing more, so they work without Docker or the RuntimeClass.
preflight() {
  for tool in aws kubectl jq; do command -v "$tool" >/dev/null || die "$tool is not installed"; done
  ACCOUNT_ID="$(aws sts get-caller-identity --query Account --output text)" ||
    die "could not read the AWS identity; check your credentials"
  [[ "$ACCOUNT_ID" =~ ^[0-9]{12}$ ]] || die "unexpected account id"
  KUBE_CONTEXT="${KUBE_CONTEXT:-$(kubectl config current-context)}" || die "no kube context"
  local endpoint context_server
  endpoint="$(aws eks describe-cluster --name "$CLUSTER_NAME" --query cluster.endpoint --output text)" ||
    die "could not describe cluster $CLUSTER_NAME in $AWS_REGION"
  context_server="$(kubectl config view --raw -o json |
    jq -r --arg c "$KUBE_CONTEXT" '. as $r | $r.contexts[] | select(.name==$c) | .context.cluster as $n | $r.clusters[] | select(.name==$n) | .cluster.server')"
  [[ "$context_server" == "$endpoint" ]] ||
    die "kube context $KUBE_CONTEXT is not cluster $CLUSTER_NAME; set KUBE_CONTEXT in .env"
  export ACCOUNT_ID KUBE_CONTEXT
  echo "account $ACCOUNT_ID, cluster $CLUSTER_NAME ($AWS_REGION), context $KUBE_CONTEXT, namespace $NAMESPACE, developer $DEVELOPER"
}

# Only the scripts that build the image or start the pod need these.
require_docker() { command -v docker >/dev/null || die "docker is not installed; build-image.sh needs it"; }
require_runtimeclass() {
  kc get runtimeclass isolated-sandbox >/dev/null || die "the isolated-sandbox RuntimeClass is missing"
}

# agent-sandbox is a shared install: read, never changed. Stops with the reader's step when it is absent.
check_agent_sandbox() {
  kc get crd sandboxes.agents.x-k8s.io >/dev/null 2>&1 ||
    die "agent-sandbox is not installed on $CLUSTER_NAME. This blueprint does not install a shared controller. Install it once, then run this again:
  kubectl apply -f https://github.com/kubernetes-sigs/agent-sandbox/releases/download/$AGENT_SANDBOX_VERSION/sandbox-with-extensions.yaml"
  local img
  img="$(kc -n agent-sandbox-system get deployment agent-sandbox-controller \
    -o jsonpath='{.spec.template.spec.containers[0].image}')" || die "could not read the agent-sandbox controller"
  echo "  agent-sandbox controller ${img##*/} (read, not changed)"
}

# aws_exists <not-found error code> <aws command...>: 0 present (stdout kept), 1 confirmed absent.
# Any other failure stops the script: a failed lookup is "could not determine", never "gone".
aws_exists() {
  local code="$1" err rc=0; shift
  err="$(mktemp "$TMP_DIR/err.XXXXXX")"
  aws "$@" 2>"$err" || rc=$?
  if [[ $rc == 0 ]]; then rm -f "$err"; return 0; fi
  if grep -q "($code)" "$err"; then rm -f "$err"; return 1; fi
  cat "$err" >&2; rm -f "$err"; die "could not determine whether it exists: aws $*"
}

# require_mark <what> <value of the ManagedBy tag>: only a resource this blueprint marked is touched.
require_mark() { [[ "$2" == "$SAMPLE" ]] || die "$1 exists and is not marked ManagedBy=$SAMPLE; not touching it"; }

# The EBS StorageClass of /cache and /var/lib/docker (a generic ephemeral volume per folder). A StorageClass is
# chosen, never changed: STORAGE_CLASS from .env, else the one default class that fits, else the blueprint's own
# (deploy/storage-class.yaml, rendered with EXTRA_TAGS), created with kubectl create only when absent. "Fits": EBS CSI,
# gp3, encrypted, reclaimPolicy Delete (the volume goes with the pod), WaitForFirstConsumer (it is made in the pod's
# zone), and a tagSpecification_N parameter for ManagedBy=rex and for each pair of EXTRA_TAGS, because the driver, not
# this blueprint, writes the tags on the volumes. The blueprint's own class must carry exactly those tags.
EBS_PROVISIONER=ebs.csi.eks.amazonaws.com
OWN_STORAGE_CLASS=rex-gp3
class_tags_jq() {  # a jq filter for one class, true when it carries every tag of $req (and no other when $exact)
  echo '([.parameters // {} | to_entries[] | select(.key | test("^tagSpecification_[0-9]+$")) | .value]) as $t
    | all($req[]; . as $r | any($t[]; . == $r)) and (if $exact then ($t | sort) == ($req | sort) else true end)'
}
# storage_class_manifest: deploy/storage-class.yaml with one tagSpecification_N line per pair of EXTRA_TAGS.
storage_class_manifest() {
  local line i=2 p
  while IFS= read -r line; do
    if [[ "$line" == *"# <EXTRA_TAG_SPECS>"* ]]; then
      if (( ${#TAG_PAIRS[@]} > 1 )); then
        for p in "${TAG_PAIRS[@]:1}"; do printf '  tagSpecification_%d: "%s"\n' "$i" "$p"; i=$((i + 1)); done
      fi
    else
      printf '%s\n' "$line"
    fi
  done <"$SAMPLE_DIR/deploy/storage-class.yaml"
}
choose_storage_class() {
  local all fits pick n req tags_ok missing
  all="$(kc get storageclass -o json)" || die "could not list the StorageClasses"
  req="$(printf '%s\n' "${TAG_PAIRS[@]}" | jq -R . | jq -sc .)"
  tags_ok="$(class_tags_jq)"
  fits='select(.provisioner==$p and .reclaimPolicy=="Delete" and .volumeBindingMode=="WaitForFirstConsumer" and ((.parameters.type // "gp3")=="gp3") and (.parameters.encrypted=="true"))'
  if [[ -n "${STORAGE_CLASS:-}" ]]; then
    pick="$(jq -r --arg p "$EBS_PROVISIONER" --arg n "$STORAGE_CLASS" ".items[] | select(.metadata.name==\$n) | $fits | .metadata.name" <<<"$all")"
    [[ -n "$pick" ]] || die "STORAGE_CLASS $STORAGE_CLASS is not a StorageClass that fits: provisioner $EBS_PROVISIONER, gp3, encrypted, reclaimPolicy Delete, WaitForFirstConsumer"
    missing="$(jq -r --argjson req "$req" --arg n "$pick" '.items[] | select(.metadata.name==$n) | ([.parameters // {} | to_entries[] | select(.key | test("^tagSpecification_[0-9]+$")) | .value]) as $t
      | [$req[] | select(. as $r | any($t[]; . == $r) | not)] | join(" ")' <<<"$all")"
    [[ -z "$missing" ]] || die "STORAGE_CLASS $pick does not carry the tags $missing (a tagSpecification_N parameter for each). The volumes would not be marked, and a class is never changed here. Add them to a class of your own, or set EXTRA_TAGS in .env to the tags it carries"
  else
    pick="$(jq -r --arg p "$EBS_PROVISIONER" --argjson req "$req" --argjson exact false "
      .items[] | select(.metadata.annotations[\"storageclass.kubernetes.io/is-default-class\"]==\"true\") | $fits | select($tags_ok) | .metadata.name" <<<"$all")"
    n="$(grep -c . <<<"$pick" || true)"
    if [[ "$n" != 1 ]]; then
      pick="$OWN_STORAGE_CLASS"
      if [[ "$(jq -r --arg n "$pick" '.items[] | select(.metadata.name==$n) | .metadata.labels["app.kubernetes.io/managed-by"] // "NONE"' <<<"$all")" == "" ]]; then
        storage_class_manifest | kc create -f - >/dev/null || die "could not create storageclass/$pick"
        echo "  no single default StorageClass fits and carries the tags ${TAG_PAIRS[*]}; created the blueprint's own storageclass/$pick"
      else
        [[ "$(jq -r --arg n "$pick" '.items[] | select(.metadata.name==$n) | .metadata.labels["app.kubernetes.io/managed-by"]' <<<"$all")" == "$SAMPLE" ]] ||
          die "storageclass/$pick exists and is not marked app.kubernetes.io/managed-by=$SAMPLE; not using it. Set STORAGE_CLASS in .env"
        [[ -n "$(jq -r --arg p "$EBS_PROVISIONER" --arg n "$pick" ".items[] | select(.metadata.name==\$n) | $fits | .metadata.name" <<<"$all")" ]] ||
          die "storageclass/$pick is marked as the blueprint's but no longer fits (EBS CSI, gp3, encrypted, reclaimPolicy Delete, WaitForFirstConsumer); it is never changed here. Delete it, or set STORAGE_CLASS in .env"
        [[ -n "$(jq -r --arg n "$pick" --argjson req "$req" --argjson exact true ".items[] | select(.metadata.name==\$n) | select($tags_ok) | .metadata.name" <<<"$all")" ]] ||
          die "storageclass/$pick is marked as the blueprint's but its tags are not ${TAG_PAIRS[*]} (the ones in .env). Class parameters cannot be edited and it is never changed here: delete it with kubectl --context $KUBE_CONTEXT delete storageclass $pick, then run this again"
        echo "  reusing the blueprint's own storageclass/$pick"
      fi
    else
      echo "  using the cluster's default storageclass/$pick (it fits and carries the tags ${TAG_PAIRS[*]}); creating no class"
    fi
  fi
  state_put STORAGE_CLASS "$pick"
}

# Render a file from deploy/ with the run's values (the IAM documents, the namespace, the optional NLB).
render() {
  sed -e "s|<NAMESPACE>|$NAMESPACE|g" -e "s|<AWS_REGION>|$AWS_REGION|g" -e "s|<DEVELOPER>|$DEVELOPER|g" \
      -e "s|<ACCOUNT_ID>|${ACCOUNT_ID:-}|g" -e "s|<DEFAULT_MODEL>|$DEFAULT_MODEL|g" -e "s|<CODEX_MODEL>|$CODEX_MODEL|g" \
      -e "s|<GATEWAY_URL>|$GATEWAY_URL|g" -e "s|<WS_GATEWAY_ARN>|${WS_GATEWAY_ARN:-}|g" \
      -e "s|<CPU>|$POD_CPU|g" -e "s|<MEMORY>|$POD_MEMORY|g" -e "s|<IMAGE>|${IMAGE:-}|g" \
      -e "s|<S3F_FS_ID>|${S3F_FS_ID:-}|g" -e "s|<S3F_AP_ID>|${S3F_AP_ID:-}|g" "$1"
}

# model_ids <file>: the Bedrock model of each AgentgatewayModel in <file>, one per line, sorted. The
# file is the cluster's answer to a server-side dry run of the rendered name table (kubectl apply
# --dry-run=server -o json): the objects after YAML parsing and the CRD's validation. Each must map
# its name, with one transformation of the field `model`, to a us.anthropic.claude-* profile on
# Bedrock Runtime (RuntimeOnly) or an openai.* model on Bedrock Mantle (MantleOnly, with Mantle's
# baseURL and signing service), and no two may share a name. These are the mistakes an edit of the
# table, as the page describes it, can make; anything else stops with the object's name.
model_ids() {
  local out
  out="$(jq -r --arg region "$AWS_REGION" '
    (if .kind == "List" then .items else [.] end) as $o
    | ([$o[] | .spec.match.model] | group_by(.) | map(select(length > 1) | "BAD more than one model is named \(.[0])") | .[]),
      ([$o[] | .metadata.name] | group_by(.) | map(select(length > 1) | "BAD more than one object is called \(.[0])") | .[]),
      ($o[]
       | .metadata.name as $n
       | ([.spec.policies.transformations[]? | select(.field == "model") | .expression | strings
           | capture("\\A\"(?<id>[^\"]+)\"\\z").id] | if length == 1 then .[0] else null end) as $id
       | if .kind != "AgentgatewayModel" or .spec.provider != "Bedrock" then "BAD \($n): not a Bedrock AgentgatewayModel"
         elif ((.spec.policies.transformations // []) | length) != 1 or $id == null
           then "BAD \($n): not exactly one transformation, of field model, to one quoted model name"
         elif ($id | test("\\Aus\\.anthropic\\.claude-[a-z0-9.-]+\\z")) then
           if .spec.bedrock.endpointPreference == "RuntimeOnly" then "ID \($id)"
           else "BAD \($n): a Claude profile needs endpointPreference RuntimeOnly" end
         elif ($id | test("\\Aopenai\\.[a-z0-9.-]+\\z")) then
           if .spec.bedrock.endpointPreference == "MantleOnly" and .spec.baseURL == "https://bedrock-mantle.\($region).api.aws"
              and .spec.policies.auth.aws.serviceName == "bedrock-mantle"
           then "ID \($id)" else "BAD \($n): a GPT model needs MantleOnly, baseURL https://bedrock-mantle.\($region).api.aws and auth.aws.serviceName bedrock-mantle" end
         else "BAD \($n): model \($id) is neither a us.anthropic.claude-* profile nor an openai.* model" end)
  ' "$1")" || { echo "could not read $1 as the dry run of charts/rex-platform/values.yaml" >&2; return 1; }
  if grep -q '^BAD ' <<<"$out"; then
    sed -n 's/^BAD /  /p' <<<"$out" >&2
    return 1
  fi
  sed -n 's/^ID //p' <<<"$out" | sort -u
}

# served_ok <variable> <pattern> <file>: the value of <variable> (CODEX_MODEL or DEFAULT_MODEL) is the
# match.model of exactly one AgentgatewayModel in <file> (the server's dry run of the table, or the
# gateway's objects as kubectl get -o json lists them), and that object, which model_ids accepts,
# maps to a model matching <pattern>. Stops otherwise.
served_ok() {
  local var="$1" pattern="$2" file="$3"
  model_ids "$file" >/dev/null || die "the gateway's model names are not a table this blueprint knows (above)"
  jq -e --arg m "${!var}" --arg p "$pattern" '
    [(if .kind == "List" then .items else [.] end)[]
     | select(.kind == "AgentgatewayModel" and .spec.match.model == $m)
     | .spec.policies.transformations[0].expression
     | select(type == "string" and test($p))] | length == 1' "$file" >/dev/null
}
# The CLIs start on these two names (the rex-developer chart), so each must be one the gateway serves.
models_ok() {
  served_ok CODEX_MODEL '\A"openai\.[a-z0-9.-]+"\z' "$1" ||
    die "CODEX_MODEL '$CODEX_MODEL' is not a GPT name the gateway serves (charts/rex-platform/values.yaml), such as gpt-5.6-terra"
  served_ok DEFAULT_MODEL '\A"us\.anthropic\.claude-[a-z0-9.-]+"\z' "$1" ||
    die "DEFAULT_MODEL '$DEFAULT_MODEL' is not a Claude name the gateway serves (charts/rex-platform/values.yaml), such as sonnet"
}

# gateway_policy <dry-run file>: the gateway role's policy, filled in from the name table (see
# model_ids), so the role may invoke exactly the Bedrock models that charts/rex-platform/values.yaml maps a name
# to: each US Claude inference profile, its foundation models only through that profile, and each
# GPT model on Bedrock Mantle.
gateway_policy() {
  local ids profiles fms gpts
  ids="$(model_ids "$1")" || die "charts/rex-platform/values.yaml is not a table this blueprint can write a policy for (above)"
  [[ -n "$ids" ]] || die "charts/rex-platform/values.yaml maps no model"
  profiles="$({ grep '^us\.' <<<"$ids" || true; } | jq -R --arg p "arn:aws:bedrock:$AWS_REGION:$ACCOUNT_ID:inference-profile/" '$p + .' | jq -s -c .)"
  fms="$({ grep '^us\.' <<<"$ids" || true; } | jq -R '"arn:aws:bedrock:*::foundation-model/" + ltrimstr("us.")' | jq -s -c .)"
  gpts="$({ grep '^openai\.' <<<"$ids" || true; } | jq -R . | jq -s -c .)"
  render "$SAMPLE_DIR/deploy/bedrock-role-policy.json" |
    jq --argjson p "$profiles" --argjson f "$fms" --argjson g "$gpts" '
      .Statement[0].Resource = $p | .Statement[1].Resource = $f |
      .Statement[1].Condition.StringEquals["bedrock:InferenceProfileArn"] = $p |
      .Statement[2].Condition.StringEquals["bedrock-mantle:Model"] = $g |
      # A family the table does not map gets no statement, rather than one with an empty list.
      .Statement |= [.[] | select(if .Sid == "TheMappedGptModelsOnBedrockMantle" then ($g | length) > 0 else ($p | length) > 0 end)]'
}

state_get() { [[ -f "$STATE_FILE" ]] && sed -n "s/^$1=//p" "$STATE_FILE" | tail -1 || true; }
state_put() { printf '%s=%s\n' "$1" "$2" >> "$STATE_FILE"; }

# ns_label <namespace>: the part-of label of the namespace ("NONE" when it has none), or "ABSENT"
# when the namespace is confirmed missing. Any failure of kubectl stops the script.
ns_label() {
  local out
  out="$(kc get namespace "$1" --ignore-not-found -o jsonpath='{.metadata.name}{" "}{.metadata.labels.app\.kubernetes\.io/part-of}')" ||
    die "could not determine whether namespace $1 exists"
  [[ -n "$out" ]] || { echo ABSENT; return; }
  out="${out#* }"
  printf '%s\n' "${out:-NONE}"
}

# shared_use: the role rex-bedrock, the AgentCore gateway and the web search roles, the ECR repository and the S3 Files file
# system, bucket and role have one name per account, not one per namespace. Sets SHARED_WHY to what still uses them outside
# NAMESPACE, or to "" when nothing does. A lookup that fails counts as "in use": it is never "none".
# shortcut: another cluster of the same account that uses these names is not visible from here; upgrade when installs span clusters.
shared_use() {
  local nss assoc found=""
  SHARED_WHY=""
  if ! nss="$(kc get namespace -l "app.kubernetes.io/part-of=$SAMPLE" -o json | jq -r --arg ns "$NAMESPACE" '[.items[].metadata.name | select(. != $ns)] | join(" ")')"; then
    SHARED_WHY="the namespaces of the other installs could not be listed"; return 0
  fi
  [[ -z "$nss" ]] || found+=" namespace(s) $nss (labelled app.kubernetes.io/part-of=$SAMPLE)"
  # A namespace whose label is gone still shows in its Pod Identity associations of the gateway and the search proxy.
  # The API takes a service account only together with a namespace, so every association of the cluster is listed and filtered here.
  if ! assoc="$(aws eks list-pod-identity-associations --cluster-name "$CLUSTER_NAME" --output json |
      jq -r --arg ns "$NAMESPACE" --arg g "$GATEWAY" '[.associations[] | select(.namespace != $ns and (.serviceAccount == $g or .serviceAccount == "rex-search"))
        | "\(.serviceAccount) in \(.namespace)"] | join(", ")')"; then
    SHARED_WHY="the Pod Identity associations of the cluster could not be listed"; return 0
  fi
  [[ -z "$assoc" ]] || found+="${found:+;} a Pod Identity association of $assoc"
  [[ -z "$found" ]] || SHARED_WHY="another install still uses it:${found}"
  return 0
}

# kc_present <kubectl get args>: 0 when the object exists, 1 when kubectl succeeds and finds nothing.
kc_present() {
  local out
  out="$(kc get "$@" --ignore-not-found -o name)" || die "could not determine whether kubectl get $* finds it"
  [[ -n "$out" ]]
}

# wait_status <what> <wanted status> <aws command that prints the status...>: polls for ten minutes.
# Waits only through creating and updating; any other status than the wanted one stops the script.
wait_status() {
  local what="$1" want="$2" status; shift 2
  for _ in $(seq 1 60); do
    status="$("$@")" || die "could not read the status of $what"
    [[ "$status" == "$want" ]] && { echo "  $what is $want"; return 0; }
    [[ "$status" == creating || "$status" == updating ]] || die "$what is $status, not $want"
    sleep 10
  done
  die "$what is $status after ten minutes, not $want"
}

# sandbox_mode: Running, Suspended, or ABSENT when the developer's Sandbox does not exist. An empty
# spec.operatingMode is the controller's default, Running. Any failure of kubectl stops the script.
sandbox_mode() {
  local out
  out="$(kc -n "$NAMESPACE" get sandbox "$SANDBOX" --ignore-not-found -o jsonpath='{.metadata.name}{" "}{.spec.operatingMode}')" ||
    die "could not read Sandbox $SANDBOX"
  [[ -n "$out" ]] || { echo ABSENT; return; }
  out="${out#* }"
  case "${out:-Running}" in
    Running|Suspended) printf '%s\n' "${out:-Running}" ;;
    *) die "Sandbox $SANDBOX has operatingMode '$out', which this blueprint does not know" ;;
  esac
}
# Helm 4 is required: the suspend and resume steps rely on its server-side apply (Helm 3 is not covered).
PLATFORM_RELEASE=rex-platform
PLATFORM_CHART="$SAMPLE_DIR/charts/rex-platform"
DEVELOPER_CHART="$SAMPLE_DIR/charts/rex-developer"
require_helm4() {
  local v
  v="$(helm version --template '{{.Version}}' 2>/dev/null)" || die "helm is not installed; this blueprint needs Helm 4 or newer"
  [[ "${v#v}" =~ ^([0-9]+)\. && "${BASH_REMATCH[1]}" -ge 4 ]] ||
    die "Helm $v is too old: this blueprint needs Helm 4 or newer (it relies on server-side apply). Install it, then run this again:
  https://helm.sh/docs/intro/install/"
}
# hm <helm args>: helm against this run's context and namespace. The charts set no metadata.namespace
# (the Helm convention), so every object goes where --namespace puts it.
hm() { helm --kube-context "$KUBE_CONTEXT" --namespace "$NAMESPACE" "$@"; }
# hm_install <release> <chart> <helm args>: every install, in the blueprint's one form,
# helm upgrade --install --create-namespace --namespace <ns> <release> <chart>. The scripts create and label
# the namespace themselves and check the label before any helm call (setup.sh step 2, require_namespace),
# so --create-namespace never creates it here: it only keeps the command the same everywhere.
hm_install() {
  local release="$1" chart="$2"; shift 2
  helm --kube-context "$KUBE_CONTEXT" upgrade --install --create-namespace --namespace "$NAMESPACE" "$release" "$chart" "$@"
}
# release_present <name>: 0 when the Helm release exists in the namespace (in any status, which it puts
# in RELEASE_STATUS: deployed, failed, pending-install, ...), 1 when it is confirmed absent.
release_present() {
  local out
  out="$(hm list --filter "^$1\$" --output json)" || die "could not list the Helm releases of $NAMESPACE"
  RELEASE_STATUS="$(jq -r '.[0].status // ""' <<<"$out")"
  [[ "$(jq length <<<"$out")" != 0 ]]
}
# write_values <suspended: true|false>: the developer's values file, the one source of the release's
# values for start, suspend, resume, expose and unexpose. Public keys come from SSH_PUBLIC_KEY_FILE, one per line.
# expose.sh records the exposed domain and source ranges in the state file; unexpose.sh empties them.
write_values() {
  local img ap dom rng sc
  sc="$(state_get STORAGE_CLASS)"; [[ -n "$sc" ]] || die "no StorageClass recorded; run setup.sh first"
  img="${IMAGE:-$(state_get IMAGE)}"; [[ -n "$img" ]] || die "no image recorded; run setup.sh first"
  # The expose values come from the state file. When it has no record of them at all for this developer
  # (another checkout, or a deleted state file) and the release exists, the release's own values are
  # kept, so an upgrade never removes a public address by accident.
  if grep -q "^EXPOSE_DOMAIN_$DEVELOPER=" "$STATE_FILE" 2>/dev/null; then
    dom="$(state_get "EXPOSE_DOMAIN_$DEVELOPER")" rng="$(state_get "EXPOSE_RANGES_$DEVELOPER")"
  elif release_present "$DEVELOPER"; then
    local cur
    cur="$(hm get values "$DEVELOPER" --output json)" ||
      die "the state file has no record of release $DEVELOPER's expose values, and the release's values could not be read; not upgrading it"
    if [[ "$(jq -r '.expose.enabled // false' <<<"$cur")" == true ]]; then
      dom="$(jq -r '.expose.domain' <<<"$cur")" rng="$(jq -r '.expose.sourceRanges | join(",")' <<<"$cur")"
      echo "  the state file has no record of release $DEVELOPER's address; keeping the release's own (expose.domain $dom)" >&2
    else
      dom="" rng=""
    fi
  else
    dom="" rng=""
  fi
  ap="$(state_get "S3F_AP_$DEVELOPER")"; [[ -n "$ap" ]] || die "no access point recorded for $DEVELOPER; run setup.sh first"
  [[ -s "$SSH_PUBLIC_KEY_FILE" ]] || die "no SSH public key at $SSH_PUBLIC_KEY_FILE; set SSH_PUBLIC_KEY_FILE in .env"
  VALUES_FILE="$TMP_DIR/values-$DEVELOPER.json"
  jq -n --arg name "$DEVELOPER" --arg image "$img" --arg fs "$(state_get S3F_FS_ID)" --arg ap "$ap" \
    --arg cpu "$POD_CPU" --arg mem "$POD_MEMORY" --arg shm "$POD_SHM" --arg dsk "$POD_DISK" --arg cdsk "$POD_CACHE_DISK" --arg ddsk "$POD_DOCKER_DISK" --arg sc "$sc" --arg dm "$DEFAULT_MODEL" --arg cm "$CODEX_MODEL" \
    --arg dom "$dom" --arg rng "$rng" --arg tags "$TAGS_EXTRA" --argjson ws "$([[ "$WEB_SEARCH" == on ]] && echo true || echo false)" \
    --argjson susp "$1" --rawfile keys "$SSH_PUBLIC_KEY_FILE" '
    {name: $name, image: $image, suspended: $susp, defaultModel: $dm, codexModel: $cm, webSearch: {enabled: $ws},
     expose: (if $dom == "" then {enabled: false} else {enabled: true, domain: $dom, sourceRanges: ($rng | split(",")), tags: $tags} end),
     sshKeys: ($keys | split("\n") | map(select(length > 0))),
     s3files: {fileSystemId: $fs, accessPointId: $ap}, pod: {cpu: $cpu, memory: $mem, shm: $shm},
     disk: {size: $dsk, cache: $cdsk, docker: $ddsk, storageClass: $sc}}' >"$VALUES_FILE"
  # EXTRA_VALUES_FILE (optional, in .env): your own Helm values file, such as podAnnotations or
  # expose.annotations. It comes BEFORE the generated file, so it cannot change anything the scripts manage
  # (name, suspended, image, keys, storage, expose.enabled/domain/sourceRanges); a relative path is from this folder.
  VALUES_ARGS=()
  if [[ -n "${EXTRA_VALUES_FILE:-}" ]]; then
    [[ "$EXTRA_VALUES_FILE" == /* ]] || EXTRA_VALUES_FILE="$SAMPLE_DIR/$EXTRA_VALUES_FILE"
    [[ -s "$EXTRA_VALUES_FILE" ]] || die "EXTRA_VALUES_FILE $EXTRA_VALUES_FILE is not a file"
    VALUES_ARGS+=(--values "$EXTRA_VALUES_FILE")
  fi
  VALUES_ARGS+=(--values "$VALUES_FILE")
}
# hm_upgrade <helm upgrade args>: helm upgrade of the developer's release. No --wait: a suspended Sandbox
# is never Ready (reason SandboxSuspended), so Helm would wait until its timeout and leave the release
# failed; the scripts wait for the pod themselves. When the upgrade stops on a field-manager conflict (a
# Sandbox that an older version of this blueprint patched with kubectl), it is run once more with
# --force-conflicts, which takes the field over, and says so.
hm_upgrade() {
  local out rc=0
  out="$(hm upgrade "$DEVELOPER" "$DEVELOPER_CHART" "$@" 2>&1)" || rc=$?
  [[ $rc == 0 ]] && return 0
  if grep -q 'conflict' <<<"$out"; then
    echo "  $(grep -m1 -o 'conflict with "[^"]*"' <<<"$out") on release $DEVELOPER; taking the fields over with --force-conflicts" >&2
    hm upgrade "$DEVELOPER" "$DEVELOPER_CHART" "$@" --force-conflicts >/dev/null && return 0
  else
    printf '%s\n' "$out" >&2
  fi
  return 1
}
# helm_set <suspended: true|false>: upgrade the developer's release with its values file and the new
# suspended value (expose.sh uses it too, for the expose values). Nothing else writes the Sandbox's
# operatingMode.
helm_set() {
  write_values "$1"
  hm_upgrade "${VALUES_ARGS[@]}" >/dev/null
}
# volume_ok: the developer's PV, when it exists, carries the mark and belongs to this Helm release.
# Returns 1 when the volume is absent. Anything else stops the script.
volume_ok() {
  local out mark rel relns
  kc_present pv "$PV" || return 1
  out="$(kc get pv "$PV" -o jsonpath='{.metadata.labels.app\.kubernetes\.io/part-of}|{.metadata.annotations.meta\.helm\.sh/release-name}|{.metadata.annotations.meta\.helm\.sh/release-namespace}')" ||
    die "could not read volume $PV"
  IFS='|' read -r mark rel relns <<<"$out"
  [[ "$mark" == "$SAMPLE" && "$rel" == "$DEVELOPER" && "$relns" == "$NAMESPACE" ]] ||
    die "volume $PV exists and is not this blueprint's (part-of '$mark', release '$rel' in '$relns'); not touching it"
}

# ts: a timestamp for log lines that cron keeps.
ts() { date -u +%FT%TZ; }

# The namespace must exist and carry the blueprint's label before anything inside it is touched.
require_namespace() {
  [[ "$(ns_label "$NAMESPACE")" == "$SAMPLE" ]] || die "namespace $NAMESPACE is not this blueprint's; run setup.sh first"
}
