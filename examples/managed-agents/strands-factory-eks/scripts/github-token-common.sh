#!/usr/bin/env bash
# Shared by github-token.sh and github-token-cleanup.sh: the settings, the flags, the account
# check and the secret's name. Sourced, never run. Written for bash 3.2.
#
# The secret's name comes from one template, here, so both scripts always mean the same secret:
#
#   strands-factory/<CLUSTER_NAME>/github-token
#
# --secret-name or SECRET_NAME replaces the whole name.
set -euo pipefail
set +x

SAMPLE=strands-factory-eks
SECRET_KEY=STRANDLY_GITHUB_TOKEN
SAMPLE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

die() { echo "error: $*" >&2; exit 1; }
say() { echo "$*" >&2; } # progress goes to stderr; stdout carries only the secret ARN

secret_name_for() { printf 'strands-factory/%s/github-token' "$1"; }

# Settings: a flag wins over the environment, which wins over .env.
FORCE=0
parse_flags() {
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --cluster)     [[ $# -ge 2 ]] || die "--cluster needs a value"; CLUSTER_NAME="$2"; shift 2 ;;
      --secret-name) [[ $# -ge 2 ]] || die "--secret-name needs a value"; SECRET_NAME="$2"; shift 2 ;;
      --repo)        [[ $# -ge 2 ]] || die "--repo needs a value"; GITHUB_REPO="$2"; shift 2 ;;
      --account)     [[ $# -ge 2 ]] || die "--account needs a value"; AWS_ACCOUNT_ID="$2"; shift 2 ;;
      --region)      [[ $# -ge 2 ]] || die "--region needs a value"; AWS_REGION="$2"; shift 2 ;;
      --force)       FORCE=1; shift ;;
      -h|--help)     sed -n '2,/^set -euo/p' "$0" | sed '$d; s/^# \{0,1\}//'; exit 0 ;;
      *)             die "unknown option: $1 (see --help)" ;;
    esac
  done
}

load_env_file() {
  [[ -f "$SAMPLE_DIR/.env" ]] || return 0
  while IFS='=' read -r _k _v; do
    case "$_k" in
      AWS_ACCOUNT_ID) AWS_ACCOUNT_ID="${AWS_ACCOUNT_ID:-$_v}" ;;
      AWS_REGION)     AWS_REGION="${AWS_REGION:-$_v}" ;;
      CLUSTER_NAME)   CLUSTER_NAME="${CLUSTER_NAME:-$_v}" ;;
      GITHUB_REPO)    GITHUB_REPO="${GITHUB_REPO:-$_v}" ;;
      SECRET_NAME)    SECRET_NAME="${SECRET_NAME:-$_v}" ;;
      PROJECT_TAG)    PROJECT_TAG="${PROJECT_TAG:-$_v}" ;;
    esac
  done < <(grep -E '^(AWS_ACCOUNT_ID|AWS_REGION|CLUSTER_NAME|GITHUB_REPO|SECRET_NAME|PROJECT_TAG)=' "$SAMPLE_DIR/.env" || true)
}

# Call after parse_flags: fills defaults, checks every value, and pins the account.
resolve_settings() {
  load_env_file
  [[ -n "${AWS_ACCOUNT_ID:-}" ]] || die "AWS_ACCOUNT_ID is not set; use --account, the environment or .env (see .env.example)"
  [[ -n "${AWS_REGION:-}" ]] || die "AWS_REGION is not set; use --region, the environment or .env"
  [[ "$AWS_ACCOUNT_ID" =~ ^[0-9]{12}$ ]] || die "AWS_ACCOUNT_ID must be 12 digits"
  if [[ -z "${SECRET_NAME:-}" ]]; then
    [[ -n "${CLUSTER_NAME:-}" ]] || die "CLUSTER_NAME is not set, and it names the secret; use --cluster, the environment or .env, or give --secret-name"
    [[ "$CLUSTER_NAME" =~ ^[A-Za-z0-9][A-Za-z0-9_-]*$ ]] || die "CLUSTER_NAME may hold letters, digits, - and _ only"
    SECRET_NAME="$(secret_name_for "$CLUSTER_NAME")"
  fi
  [[ "$SECRET_NAME" =~ ^[A-Za-z0-9/_+=.@-]+$ ]] || die "the secret name has a character Secrets Manager does not allow"
  PROJECT_TAG="${PROJECT_TAG:-strands-factory-demo}"
  [[ "$PROJECT_TAG" =~ ^[A-Za-z0-9_.:/=+@-]+$ ]] || die "PROJECT_TAG has a character a tag value does not allow"
  for c in aws python3; do command -v "$c" >/dev/null 2>&1 || die "missing command: $c"; done

  local caller
  caller="$(aws sts get-caller-identity --query '[Account,Arn]' --output text)" || die "could not read the caller identity"
  say "caller: $caller"
  [[ "$(cut -f1 <<<"$caller")" == "$AWS_ACCOUNT_ID" ]] || die "the caller's account is not $AWS_ACCOUNT_ID; stopping before any change"
  say "region: $AWS_REGION, secret: $SECRET_NAME"
}

# Prints present, absent or deleting (scheduled for deletion). Any other failure is
# "could not determine" and stops the script.
secret_state() {
  local out
  if out="$(aws secretsmanager describe-secret --region "$AWS_REGION" --secret-id "$SECRET_NAME" \
        --query 'DeletedDate' --output text 2>&1)"; then
    [[ "$out" == "None" ]] && echo present || echo deleting
  elif [[ "$out" == *ResourceNotFoundException* ]]; then
    echo absent
  else
    die "could not determine whether secret $SECRET_NAME exists: $out"
  fi
}

# The secret is the blueprint's when it carries ManagedBy=strands-factory-eks.
secret_is_ours() {
  [[ "$(aws secretsmanager describe-secret --region "$AWS_REGION" --secret-id "$SECRET_NAME" \
        --query "Tags[?Key=='ManagedBy'].Value | [0]" --output text)" == "$SAMPLE" ]]
}
