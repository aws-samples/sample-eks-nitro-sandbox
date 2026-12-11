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

load_env() {
  [[ -f "$SAMPLE_DIR/.env" ]] && { set -a; source "$SAMPLE_DIR/.env"; set +a; }
  : "${CLUSTER_NAME:=sandbox-demo}" "${AWS_REGION:=us-west-2}" "${NAMESPACE:=rex}" "${DEVELOPER:=dev1}"
  : "${DEFAULT_MODEL:=sonnet}" "${CODEX_MODEL:=gpt-5.6-terra}"
  : "${POD_CPU:=4}" "${POD_MEMORY:=8Gi}" "${SSH_PUBLIC_KEY_FILE:=$HOME/.ssh/id_ed25519.pub}"
  : "${ROLE_NAME:=rex-bedrock}" "${REPOSITORY:=rex}"
  [[ -z "${MODEL_ID:-}" ]] ||
    die "MODEL_ID is no longer used: the gateway maps model names (deploy/models.yaml); set DEFAULT_MODEL to opus, sonnet or haiku"
  [[ "$DEVELOPER" =~ ^[a-z0-9]([a-z0-9-]{0,20}[a-z0-9])?$ ]] ||
    die "DEVELOPER '$DEVELOPER' must be lower case letters, digits and dashes, 22 characters at most"
  # These values are written into the pod's manifest (and from there into sshd's configuration), so
  # each is held to the characters its kind of value uses.
  [[ "$NAMESPACE" =~ ^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$ ]] || die "NAMESPACE '$NAMESPACE' is not a Kubernetes namespace name"
  [[ "$AWS_REGION" =~ ^[a-z]{2}(-[a-z]+)+-[0-9]$ ]] || die "AWS_REGION '$AWS_REGION' is not a Region name"
  # The CLIs ask the gateway for these names, so each must be one the gateway serves (deploy/models.yaml).
  [[ "$DEFAULT_MODEL" =~ ^(opus|sonnet|haiku)$ ]] || die "DEFAULT_MODEL '$DEFAULT_MODEL' is not opus, sonnet or haiku"
  # Whether the gateway serves these names is checked against its objects (models_ok).
  [[ "$CODEX_MODEL" =~ ^[a-z0-9][a-z0-9.-]*$ ]] || die "CODEX_MODEL '$CODEX_MODEL' is not a model name, such as gpt-5.6-terra"
  [[ "$POD_CPU" =~ ^[0-9]+(m|\.[0-9]+)?$ ]] || die "POD_CPU '$POD_CPU' is not a CPU quantity such as 4 or 2500m"
  [[ "$POD_MEMORY" =~ ^[0-9]+(Mi|Gi)$ ]] || die "POD_MEMORY '$POD_MEMORY' is not a memory quantity such as 8Gi"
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

# Render a file from deploy/ with the run's values.
render() {
  sed -e "s|<NAMESPACE>|$NAMESPACE|g" -e "s|<AWS_REGION>|$AWS_REGION|g" -e "s|<DEVELOPER>|$DEVELOPER|g" \
      -e "s|<ACCOUNT_ID>|${ACCOUNT_ID:-}|g" -e "s|<DEFAULT_MODEL>|$DEFAULT_MODEL|g" -e "s|<CODEX_MODEL>|$CODEX_MODEL|g" \
      -e "s|<GATEWAY_URL>|$GATEWAY_URL|g" \
      -e "s|<CPU>|$POD_CPU|g" -e "s|<MEMORY>|$POD_MEMORY|g" -e "s|<IMAGE>|${IMAGE:-}|g" \
      -e "s|<S3F_FS_ID>|${S3F_FS_ID:-}|g" -e "s|<S3F_AP_ID>|${S3F_AP_ID:-}|g" \
      -e "s|<SOURCE_RANGES>|${SOURCE_RANGES_YAML:-}|g" "$1"
}

# model_ids <file>: the Bedrock model of each AgentgatewayModel in <file>, one per line, sorted. The
# file is the cluster's answer to a server-side dry run of the rendered name table (kubectl apply
# --dry-run=server -o json), so it is the objects as the API server would store them, after YAML
# parsing and the CRD's validation. Each must be an AgentgatewayModel in the blueprint's namespace,
# with its label, attached to the http listener of the blueprint's Gateway, provider Bedrock in
# AWS_REGION, and exactly one transformation, of the field `model`, to one quoted model name: a
# us.anthropic.claude-* profile on Bedrock Runtime (RuntimeOnly, no baseURL or auth) or an openai.*
# model on Bedrock Mantle (MantleOnly, Mantle's baseURL in AWS_REGION, signed for bedrock-mantle in
# AWS_REGION). Any other object fails with its name, and nothing is printed.
model_ids() {
  local out
  out="$(jq -r --arg ns "$NAMESPACE" --arg region "$AWS_REGION" --arg gw "$GATEWAY" --arg mark "$SAMPLE" '
    (if .kind == "List" then .items else [.] end)[]
    | (.metadata.name // "?") as $n
    | (.spec.policies.transformations // []) as $t
    | (if ($t | length) == 1 and ($t[0].expression | type) == "string"
       then ([$t[0].expression | capture("\\A\"(?<id>[^\"]+)\"\\z") | .id] | first) else null end) as $id
    | if .kind != "AgentgatewayModel" or .apiVersion != "agentgateway.dev/v1alpha1" then "BAD \($n): kind \(.kind)"
      elif .metadata.namespace != $ns then "BAD \($n): namespace \(.metadata.namespace), not \($ns)"
      elif (.metadata.labels["app.kubernetes.io/managed-by"] // "") != $mark then "BAD \($n): no label app.kubernetes.io/managed-by=\($mark)"
      elif .spec.parentRefs != [{group: "gateway.networking.k8s.io", kind: "Gateway", name: $gw, sectionName: "http"}]
        then "BAD \($n): not attached to the http listener of Gateway \($gw) alone"
      elif (.spec.match.model | type) != "string" or (.spec.match.model | test("\\A[a-z0-9][a-z0-9.-]*\\z") | not)
        then "BAD \($n): match.model is not a model name"
      elif .spec.provider != "Bedrock" then "BAD \($n): provider \(.spec.provider), not Bedrock"
      elif .spec.bedrock.region != $region then "BAD \($n): bedrock.region \(.spec.bedrock.region), not \($region)"
      elif ($t | length) != 1 or $t[0].field != "model" or $id == null
        then "BAD \($n): not exactly one transformation, of field model, to one quoted model name"
      elif ($id | test("\\Aus\\.anthropic\\.claude-[a-z0-9.-]+\\z")) then
        if .spec.bedrock.endpointPreference == "RuntimeOnly" and .spec.baseURL == null and .spec.policies.auth == null
        then "ID \($id)" else "BAD \($n): a Claude profile needs endpointPreference RuntimeOnly and no baseURL or auth" end
      elif ($id | test("\\Aopenai\\.[a-z0-9.-]+\\z")) then
        if .spec.bedrock.endpointPreference == "MantleOnly" and .spec.baseURL == "https://bedrock-mantle.\($region).api.aws"
           and .spec.policies.auth == {aws: {serviceName: "bedrock-mantle", region: $region}}
        then "ID \($id)" else "BAD \($n): a GPT model needs MantleOnly, baseURL https://bedrock-mantle.\($region).api.aws and auth.aws {serviceName: bedrock-mantle, region: \($region)}" end
      else "BAD \($n): model \($id) is neither a us.anthropic.claude-* profile nor an openai.* model" end
  ' "$1")" || { echo "could not read $1 as the dry run of deploy/models.yaml" >&2; return 1; }
  # A name the gateway matches on means one model, and an object name one object: two objects with
  # the same match.model, or with the same metadata.name (the later would replace the earlier), are
  # refused.
  local dups
  dups="$(jq -r '(if .kind == "List" then .items else [.] end) as $o
    | ([$o[] | .spec.match.model | strings] | group_by(.) | map(select(length > 1) | "more than one model is named " + .[0]) | .[]),
      ([$o[] | .metadata.name | strings] | group_by(.) | map(select(length > 1) | "more than one object is called " + .[0]) | .[])' "$1")" ||
    { echo "could not read $1 as the dry run of deploy/models.yaml" >&2; return 1; }
  [[ -z "$dups" ]] || { sed 's/^/  /' <<<"$dups" >&2; return 1; }
  if grep -q '^BAD ' <<<"$out"; then
    sed -n 's/^BAD /  /p' <<<"$out" >&2
    return 1
  fi
  sed -n 's/^ID //p' <<<"$out" | sort -u
}

# gateway_models <file>: every AgentgatewayModel in the namespace that names Gateway GATEWAY as a
# parent, whatever made it, as a List in <file>. An object another tool attached to the blueprint's
# gateway is in it, so model_ids refuses it (it lacks the blueprint's label) rather than letting it
# share a name the gateway serves.
gateway_models() {
  kc -n "$NAMESPACE" get agentgatewaymodels -o json |
    jq --arg gw "$GATEWAY" '{kind: "List", items: [.items[] | select(any(.spec.parentRefs[]?; (.name // "") == $gw))]}' >"$1" ||
    die "could not list the AgentgatewayModels in $NAMESPACE"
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
# The CLIs start on these two names (deploy/sandbox.yaml), so each must be one the gateway serves.
models_ok() {
  served_ok CODEX_MODEL '\A"openai\.[a-z0-9.-]+"\z' "$1" ||
    die "CODEX_MODEL '$CODEX_MODEL' is not a GPT name the gateway serves (deploy/models.yaml), such as gpt-5.6-terra"
  served_ok DEFAULT_MODEL '\A"us\.anthropic\.claude-[a-z0-9.-]+"\z' "$1" ||
    die "DEFAULT_MODEL '$DEFAULT_MODEL' is not a Claude name the gateway serves (deploy/models.yaml), such as sonnet"
}

# gateway_policy <dry-run file>: the gateway role's policy, filled in from the name table (see
# model_ids), so the role may invoke exactly the Bedrock models that deploy/models.yaml maps a name
# to: each US Claude inference profile, its foundation models only through that profile, and each
# GPT model on Bedrock Mantle.
gateway_policy() {
  local ids profiles fms gpts
  ids="$(model_ids "$1")" || die "deploy/models.yaml is not a table this blueprint can write a policy for (above)"
  [[ -n "$ids" ]] || die "deploy/models.yaml maps no model"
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

# ns_label <namespace>: the managed-by label of the namespace ("NONE" when it has none), or "ABSENT"
# when the namespace is confirmed missing. Any failure of kubectl stops the script.
ns_label() {
  local out
  out="$(kc get namespace "$1" --ignore-not-found -o jsonpath='{.metadata.name}{" "}{.metadata.labels.app\.kubernetes\.io/managed-by}')" ||
    die "could not determine whether namespace $1 exists"
  [[ -n "$out" ]] || { echo ABSENT; return; }
  out="${out#* }"
  printf '%s\n' "${out:-NONE}"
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
# ts: a timestamp for log lines that cron keeps.
ts() { date -u +%FT%TZ; }

# The namespace must exist and carry the blueprint's label before anything inside it is touched.
require_namespace() {
  [[ "$(ns_label "$NAMESPACE")" == "$SAMPLE" ]] || die "namespace $NAMESPACE is not this blueprint's; run setup.sh first"
}
