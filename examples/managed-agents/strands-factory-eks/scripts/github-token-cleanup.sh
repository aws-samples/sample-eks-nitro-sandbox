#!/usr/bin/env bash
# Remove the GitHub token that scripts/github-token.sh stored.
#
#   ./scripts/github-token-cleanup.sh
#
# It takes the same AWS_ACCOUNT_ID, AWS_REGION and SECRET_NAME as the setup script, from the
# environment or .env. It removes the key STRANDLY_GITHUB_TOKEN. If no other key is left and
# the secret is tagged ManagedBy=strands-factory-eks, it deletes the secret with a 7-day
# recovery window. A secret with other keys, such as the factory's config secret, keeps them.
# Revoke the token on github.com as well.
set -euo pipefail
set +x

SAMPLE=strands-factory-eks
SECRET_KEY=STRANDLY_GITHUB_TOKEN
SAMPLE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

die() { echo "error: $*" >&2; exit 1; }

if [[ -f "$SAMPLE_DIR/.env" ]]; then
  while IFS='=' read -r _k _v; do
    case "$_k" in
      AWS_ACCOUNT_ID) AWS_ACCOUNT_ID="${AWS_ACCOUNT_ID:-$_v}" ;;
      AWS_REGION)     AWS_REGION="${AWS_REGION:-$_v}" ;;
      SECRET_NAME)    SECRET_NAME="${SECRET_NAME:-$_v}" ;;
    esac
  done < <(grep -E '^(AWS_ACCOUNT_ID|AWS_REGION|SECRET_NAME)=' "$SAMPLE_DIR/.env" || true)
fi
for v in AWS_ACCOUNT_ID AWS_REGION SECRET_NAME; do
  [[ -n "${!v:-}" ]] || die "$v is not set; set it in the environment or in $SAMPLE_DIR/.env (see .env.example)"
done
[[ "$AWS_ACCOUNT_ID" =~ ^[0-9]{12}$ ]] || die "AWS_ACCOUNT_ID must be 12 digits"
for c in aws python3; do command -v "$c" >/dev/null 2>&1 || die "missing command: $c"; done

caller="$(aws sts get-caller-identity --query '[Account,Arn]' --output text)" || die "could not read the caller identity"
echo "caller: $caller"
[[ "$(cut -f1 <<<"$caller")" == "$AWS_ACCOUNT_ID" ]] || die "the caller's account is not $AWS_ACCOUNT_ID; stopping before any change"

if ! arn="$(aws secretsmanager describe-secret --region "$AWS_REGION" --secret-id "$SECRET_NAME" --query ARN --output text 2>&1)"; then
  [[ "$arn" == *ResourceNotFoundException* ]] && { echo "secret $SECRET_NAME is absent"; exit 0; }
  die "could not determine whether secret $SECRET_NAME exists: $arn"
fi
mark="$(aws secretsmanager describe-secret --region "$AWS_REGION" --secret-id "$SECRET_NAME" \
  --query "Tags[?Key=='ManagedBy'].Value | [0]" --output text)"

current="$(aws secretsmanager get-secret-value --region "$AWS_REGION" --secret-id "$SECRET_NAME" --query SecretString --output text)"
rest="$(KEY="$SECRET_KEY" python3 -c '
import json, os, sys
d = json.loads(sys.stdin.read() or "{}")
d.pop(os.environ["KEY"], None)
print(json.dumps(d))
' <<<"$current")"
current=""
others="$(python3 -c 'import json,sys; print(len(json.load(sys.stdin)))' <<<"$rest")"

if [[ "$others" == "0" && "$mark" == "$SAMPLE" ]]; then
  when="$(aws secretsmanager delete-secret --region "$AWS_REGION" --secret-id "$SECRET_NAME" \
    --recovery-window-in-days 7 --query DeletionDate --output text)"
  echo "deleted secret $arn; recoverable until $when"
elif [[ "$others" == "0" ]]; then
  die "secret $SECRET_NAME holds only the token but is not tagged ManagedBy=$SAMPLE; not deleting it"
else
  printf '%s' "$rest" | aws secretsmanager put-secret-value --region "$AWS_REGION" --secret-id "$SECRET_NAME" \
    --secret-string file:///dev/stdin --query ARN --output text >/dev/null
  echo "removed key $SECRET_KEY from $arn; its $others other key(s) stay"
fi
rest=""
