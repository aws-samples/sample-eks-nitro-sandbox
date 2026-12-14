#!/usr/bin/env bash
# Shared helpers for setup.sh and clean.sh. Sourced, never run.
SAMPLE=strands-stash
SAMPLE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
REPO_ROOT="$(cd "$SAMPLE_DIR/../../.." && pwd)"
TMP_DIR="$REPO_ROOT/tmp/$SAMPLE"
STATE_FILE="$TMP_DIR/state.env"
mkdir -p "$TMP_DIR"

say() { printf '\n== %s\n' "$*"; }
die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }

load_env() {
  [[ -f "$SAMPLE_DIR/.env" ]] && { set -a; source "$SAMPLE_DIR/.env"; set +a; }
  : "${CLUSTER_NAME:=sandbox-demo}" "${AWS_REGION:=us-west-2}" "${NAMESPACE:=strands-stash}"
  : "${BEDROCK_MODEL_ID:=global.anthropic.claude-sonnet-4-5-20250929-v1:0}"
  FOUNDATION_MODEL_ID="${BEDROCK_MODEL_ID#*.}"
  export CLUSTER_NAME AWS_REGION AWS_DEFAULT_REGION="$AWS_REGION" NAMESPACE BEDROCK_MODEL_ID
  ROLE_NAME="${ROLE_NAME:-strands-stash-pod}"
  REPOSITORY="${REPOSITORY:-strands-stash}"
  MEMORY_NAME="${MEMORY_NAME:-strands_stash_memory}"
  GATEWAY_NAME="${GATEWAY_NAME:-strands-stash-gw}"
  GATEWAY_ROLE_NAME="${GATEWAY_ROLE_NAME:-strands-stash-gw}"
  KB_NAME="${KB_NAME:-strands-stash-kb}"
  KB_ROLE_NAME="${KB_ROLE_NAME:-strands-stash-kb}"
  TEAM_MEMORY_NAME="${TEAM_MEMORY_NAME:-strands_stash_team}"
}

# Every kubectl call names its context, so a context another session switches to is never used.
kc() { kubectl --context "$KUBE_CONTEXT" "$@"; }

# Check the account and that the context points at the cluster the variables name.
preflight() {
  for tool in aws kubectl docker jq; do command -v "$tool" >/dev/null || die "$tool is not installed"; done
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
  kc get runtimeclass isolated-sandbox >/dev/null || die "the isolated-sandbox RuntimeClass is missing"
  KB_BUCKET="${KB_BUCKET:-strands-stash-kb-$ACCOUNT_ID-$AWS_REGION}"
  export ACCOUNT_ID KUBE_CONTEXT KB_BUCKET
  echo "account $ACCOUNT_ID, cluster $CLUSTER_NAME ($AWS_REGION), context $KUBE_CONTEXT, namespace $NAMESPACE"
}

# aws_exists <not-found error code> <aws command...>: 0 present (stdout kept), 1 confirmed absent.
# Any other failure stops the script: a failed lookup is "could not determine", never "gone".
aws_exists() {
  local code="$1" err rc=0; shift
  err="$(mktemp "$TMP_DIR/err.XXXXXX")"
  aws "$@" 2>"$err" || rc=$?
  if [[ $rc == 0 ]]; then rm -f "$err"; return 0; fi
  if grep -q "($code)" "$err"; then rm -f "$err"; return 1; fi
  cat "$err" >&2; die "could not determine whether it exists: aws $*"
}

# require_mark <what> <value of the ManagedBy tag>: only a resource this sample marked is touched.
require_mark() { [[ "$2" == "$SAMPLE" ]] || die "$1 exists and is not marked ManagedBy=$SAMPLE; not touching it"; }

# Render a file from deploy/ with the run's values.
render() {
  sed -e "s|<NAMESPACE>|$NAMESPACE|g" -e "s|<AWS_REGION>|$AWS_REGION|g" \
      -e "s|<ACCOUNT_ID>|$ACCOUNT_ID|g" -e "s|<BEDROCK_MODEL_ID>|$BEDROCK_MODEL_ID|g" \
      -e "s|<FOUNDATION_MODEL_ID>|$FOUNDATION_MODEL_ID|g" -e "s|<MEMORY_ARN>|${MEMORY_ARN:-}|g" \
      -e "s|<KB_BUCKET>|${KB_BUCKET:-}|g" -e "s|<KB_ARN>|${KB_ARN:-}|g" -e "s|<KB_ID>|${KB_ID:-}|g" \
      -e "s|<TEAM_MEMORY_ARN>|${TEAM_MEMORY_ARN:-}|g" -e "s|<GATEWAY_ARN>|${GATEWAY_ARN:-}|g" -e "s|<GATEWAY_URL>|${GATEWAY_URL:-}|g" \
      -e "s|<SESSION>|${SESSION:-}|g" -e "s|<S3F_FS_ID>|${S3F_FS_ID:-}|g" -e "s|<S3F_AP_ID>|${S3F_AP_ID:-}|g" \
      -e "s|<IMAGE>|${IMAGE:-}|g" "$1"
}

state_get() { [[ -f "$STATE_FILE" ]] && sed -n "s/^$1=//p" "$STATE_FILE" | tail -1 || true; }
state_put() { printf '%s=%s\n' "$1" "$2" >> "$STATE_FILE"; }

# ns_label <namespace>: prints the managed-by label of the namespace ("NONE" when it has none), or
# "ABSENT" when the namespace is confirmed missing (kubectl succeeds and prints nothing).
# Any failure of kubectl stops the script.
ns_label() {
  local out
  out="$(kc get namespace "$1" --ignore-not-found -o jsonpath='{.metadata.name}{" "}{.metadata.labels.app\.kubernetes\.io/managed-by}')" ||
    die "could not determine whether namespace $1 exists"
  [[ -n "$out" ]] || { echo ABSENT; return; }
  out="${out#* }"
  printf '%s\n' "${out:-NONE}"
}

# memory_ids [all]: the ids of this sample's memories that are not being deleted, or with "all"
# every one of them, those being deleted included. A failed list stops the script.
memory_ids() {
  local listed query="memories[?status!='DELETING'].id" name="${2:-$MEMORY_NAME}"
  [[ "${1:-}" == all ]] && query="memories[].id"
  listed="$(aws bedrock-agentcore-control list-memories --query "$query" --output text)" ||
    die "could not list the AgentCore memories"
  for id in $listed; do [[ "$id" == "$name"-* ]] && echo "$id"; done
  return 0
}

# ensure_memory <name> <strategies json>: creates the sample's memory, or reuses the one that carries
# the mark, and waits until it is ACTIVE. Sets MEM_ID and MEM_ARN.
ensure_memory() {
  local name="$1" strategies="$2" id status
  local ids
  MEM_ID=""
  ids="$(memory_ids live "$name")" || die "could not list the AgentCore memories"
  for id in $ids; do MEM_ID="$id"; done
  if [[ -n "$MEM_ID" ]]; then
    MEM_ARN="$(aws bedrock-agentcore-control get-memory --memory-id "$MEM_ID" --query memory.arn --output text)"
    require_mark "memory $MEM_ID" "$(aws bedrock-agentcore-control list-tags-for-resource \
      --resource-arn "$MEM_ARN" --query 'tags.ManagedBy' --output text)"
  else
    MEM_ID="$(aws bedrock-agentcore-control create-memory --name "$name" --event-expiry-duration 7 \
      --tags ManagedBy="$SAMPLE",auto-delete=no --memory-strategies "$strategies" --query memory.id --output text)"
    MEM_ARN="$(aws bedrock-agentcore-control get-memory --memory-id "$MEM_ID" --query memory.arn --output text)"
  fi
  for _ in $(seq 1 60); do
    status="$(aws bedrock-agentcore-control get-memory --memory-id "$MEM_ID" --query memory.status --output text)"
    [[ "$status" == ACTIVE ]] && break
    [[ "$status" == FAILED ]] && die "memory $MEM_ID failed"
    sleep 10
  done
  [[ "$status" == ACTIVE ]] || die "memory $MEM_ID is $status after 10 minutes"
  echo "  memory $MEM_ID is ACTIVE"
}

# need_tags <what> <ManagedBy value> <auto-delete value>: every AWS resource the sample made
# carries ManagedBy=strands-stash and auto-delete=no, or the script stops.
need_tags() {
  [[ "$2" == "$SAMPLE" && "$3" == "no" ]] ||
    die "$1 is missing the tags ManagedBy=$SAMPLE and auto-delete=no (found '$2' and '$3')"
  echo "  $1: ManagedBy=$2, auto-delete=$3"
}

# kc_present <kubectl get args>: 0 when the object exists, 1 when kubectl succeeds and finds nothing.
# Any failure of kubectl stops the script.
kc_present() {
  local out
  out="$(kc get "$@" --ignore-not-found -o name)" || die "could not determine whether kubectl get $* finds it"
  [[ -n "$out" ]]
}

# wait_status <what> <wanted status> <aws command that prints the status...>: polls for ten minutes.
wait_status() {
  local what="$1" want="$2" status; shift 2
  for _ in $(seq 1 60); do
    status="$("$@")" || die "could not read the status of $what"
    [[ "$status" == "$want" ]] && { echo "  $what is $want"; return 0; }
    [[ "$status" == *FAILED* ]] && die "$what is $status"
    sleep 10
  done
  die "$what is $status after ten minutes, not $want"
}
