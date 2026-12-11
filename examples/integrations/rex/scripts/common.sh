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
  : "${MODEL_ID:=us.anthropic.claude-sonnet-5-5}" "${CODEX_MODEL:=openai.gpt-5.6-terra}"
  : "${POD_CPU:=4}" "${POD_MEMORY:=8Gi}" "${SSH_PUBLIC_KEY_FILE:=$HOME/.ssh/id_ed25519.pub}"
  : "${ROLE_NAME:=rex-bedrock}" "${REPOSITORY:=rex}"
  [[ "$DEVELOPER" =~ ^[a-z0-9]([a-z0-9-]{0,20}[a-z0-9])?$ ]] ||
    die "DEVELOPER '$DEVELOPER' must be lower case letters, digits and dashes, 22 characters at most"
  # These values are written into the pod's manifest (and from there into sshd's configuration), so
  # each is held to the characters its kind of value uses.
  [[ "$NAMESPACE" =~ ^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$ ]] || die "NAMESPACE '$NAMESPACE' is not a Kubernetes namespace name"
  [[ "$AWS_REGION" =~ ^[a-z]{2}(-[a-z]+)+-[0-9]$ ]] || die "AWS_REGION '$AWS_REGION' is not a Region name"
  local v
  for v in MODEL_ID CODEX_MODEL; do
    [[ "${!v}" =~ ^[A-Za-z0-9][A-Za-z0-9._:-]{0,199}$ ]] || die "$v '${!v}' is not a Bedrock model or inference profile ID"
  done
  # The pod's role may invoke this one inference profile (deploy/bedrock-role-policy.json).
  [[ "$MODEL_ID" =~ ^[a-z]+(-[a-z]+)?\.anthropic\. ]] ||
    die "MODEL_ID '$MODEL_ID' is not an Anthropic inference profile ID such as us.anthropic.claude-sonnet-5-5"
  [[ "$POD_CPU" =~ ^[0-9]+(m|\.[0-9]+)?$ ]] || die "POD_CPU '$POD_CPU' is not a CPU quantity such as 4 or 2500m"
  [[ "$POD_MEMORY" =~ ^[0-9]+(Mi|Gi)$ ]] || die "POD_MEMORY '$POD_MEMORY' is not a memory quantity such as 8Gi"
  export CLUSTER_NAME AWS_REGION AWS_DEFAULT_REGION="$AWS_REGION" NAMESPACE DEVELOPER
  SANDBOX="rex-$DEVELOPER"; PV="rex-$NAMESPACE-$DEVELOPER"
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
      -e "s|<ACCOUNT_ID>|${ACCOUNT_ID:-}|g" -e "s|<MODEL_ID>|$MODEL_ID|g" -e "s|<CODEX_MODEL>|$CODEX_MODEL|g" \
      -e "s|<CPU>|$POD_CPU|g" -e "s|<MEMORY>|$POD_MEMORY|g" -e "s|<IMAGE>|${IMAGE:-}|g" \
      -e "s|<S3F_FS_ID>|${S3F_FS_ID:-}|g" -e "s|<S3F_AP_ID>|${S3F_AP_ID:-}|g" \
      -e "s|<SOURCE_RANGES>|${SOURCE_RANGES_YAML:-}|g" "$1"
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

# The namespace must exist and carry the blueprint's label before anything inside it is touched.
require_namespace() {
  [[ "$(ns_label "$NAMESPACE")" == "$SAMPLE" ]] || die "namespace $NAMESPACE is not this blueprint's; run setup.sh first"
}
