#!/usr/bin/env bash
# Store the Strands Factory's GitHub token (the one use_github writes with) in AWS Secrets
# Manager, without the token ever reaching a command line, a file, your shell history or the
# screen.
#
#   ./scripts/github-token.sh
#
# Settings come from the environment, or from .env in this folder (the environment wins):
#   AWS_ACCOUNT_ID  the account the secret belongs in; the script stops on any other account
#   AWS_REGION      the Region of the secret
#   GITHUB_REPO     owner/repo, the one repository the token may write to
#   SECRET_NAME     the secret to create, or the factory's config secret to add the key to
# AWS_PROFILE is optional; without it the AWS CLI uses its default credential chain.
#
# The factory reads one JSON config secret, named {name}/{environment}/config by its Backend
# stack, and takes the token from the key STRANDLY_GITHUB_TOKEN. Before the factory is
# deployed, set SECRET_NAME to a name of your own: the script creates that secret with the
# one key and tags it ManagedBy=strands-factory-eks. After the deploy, set SECRET_NAME to the
# config secret and MERGE_INTO_UNTAGGED=1: the script then sets only that key and keeps every
# other key as it is.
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
      GITHUB_REPO)    GITHUB_REPO="${GITHUB_REPO:-$_v}" ;;
      SECRET_NAME)    SECRET_NAME="${SECRET_NAME:-$_v}" ;;
    esac
  done < <(grep -E '^(AWS_ACCOUNT_ID|AWS_REGION|GITHUB_REPO|SECRET_NAME)=' "$SAMPLE_DIR/.env" || true)
fi
for v in AWS_ACCOUNT_ID AWS_REGION GITHUB_REPO SECRET_NAME; do
  [[ -n "${!v:-}" ]] || die "$v is not set; set it in the environment or in $SAMPLE_DIR/.env (see .env.example)"
done
[[ "$AWS_ACCOUNT_ID" =~ ^[0-9]{12}$ ]] || die "AWS_ACCOUNT_ID must be 12 digits"
[[ "$GITHUB_REPO" =~ ^[A-Za-z0-9-]+/[A-Za-z0-9._-]+$ ]] || die "GITHUB_REPO must look like owner/repo"
[[ "$SECRET_NAME" =~ ^[A-Za-z0-9/_+=.@-]+$ ]] || die "SECRET_NAME has a character Secrets Manager does not allow"
GITHUB_OWNER="${GITHUB_REPO%%/*}"

for c in aws curl python3 mktemp; do command -v "$c" >/dev/null 2>&1 || die "missing command: $c"; done

TOKEN=""
work="$(mktemp -d)"
trap 'TOKEN=""; rm -rf "$work"' EXIT

caller="$(aws sts get-caller-identity --query '[Account,Arn]' --output text)" || die "could not read the caller identity"
echo "caller: $caller"
[[ "$(cut -f1 <<<"$caller")" == "$AWS_ACCOUNT_ID" ]] || die "the caller's account is not $AWS_ACCOUNT_ID; stopping before any change"
echo "region: $AWS_REGION, secret: $SECRET_NAME, key: $SECRET_KEY, repository: $GITHUB_REPO"

cat <<EOF

Make the token on github.com first:

  1. Sign in to github.com as the account the factory writes as.
  2. Open Settings, then Developer settings, then Personal access tokens, then Fine-grained tokens.
  3. Choose Generate new token.
  4. Expiration: a short one, such as 7 days.
  5. Resource owner: $GITHUB_OWNER.
  6. Repository access: Only select repositories, then pick $GITHUB_REPO and nothing else.
  7. Repository permissions:
       Contents: Read and write
       Issues: Read and write
       Pull requests: Read and write
       Metadata: Read-only (GitHub sets this one itself)
     Leave every other permission at No access, and add no account permissions.
  8. Choose Generate token, then copy it.

EOF

read -rs -p "Paste the token, then press Enter (nothing is shown): " TOKEN
echo
[[ -n "$TOKEN" ]] || die "no token was entered"
[[ "$TOKEN" == github_pat_* ]] || die "this is not a fine-grained token (those start with github_pat_)"

# The header reaches curl on standard input (--config -), so the token is not on its command line.
gh_get() { # path, file for the response headers
  printf 'header = "Authorization: Bearer %s"\nheader = "Accept: application/vnd.github+json"\nheader = "X-GitHub-Api-Version: 2022-11-28"\n' "$TOKEN" \
    | curl -sS --max-time 20 --config - -D "$2" "https://api.github.com$1"
}

user_out="$(gh_get /user "$work/user.h")" || die "could not reach api.github.com"
login="$(python3 -c 'import json,sys; print(json.load(sys.stdin).get("login",""))' <<<"$user_out" 2>/dev/null || true)"
[[ -n "$login" ]] || die "GitHub refused the token"
expiry="$(grep -i '^github-authentication-token-expiration:' "$work/user.h" | cut -d' ' -f2- | tr -d '\r' || true)"
echo "token login: $login"
echo "token expires: ${expiry:-not reported}"

repo_out="$(gh_get "/repos/$GITHUB_REPO" "$work/repo.h")" || die "could not read $GITHUB_REPO"
repo_ok="$(python3 -c '
import json, sys
d = json.load(sys.stdin)
p = d.get("permissions") or {}
print("ok" if d.get("full_name") and p.get("push") else "no-write" if d.get("full_name") else "no-access")
' <<<"$repo_out" 2>/dev/null || echo no-access)"
case "$repo_ok" in
  ok)       echo "repository access: $GITHUB_REPO, write allowed" ;;
  no-write) die "the token can read $GITHUB_REPO but not write to it; give it Contents: Read and write" ;;
  *)        die "the token cannot see $GITHUB_REPO; pick it under Repository access" ;;
esac

if arn="$(aws secretsmanager describe-secret --region "$AWS_REGION" --secret-id "$SECRET_NAME" --query ARN --output text 2>"$work/sm.err")"; then
  mark="$(aws secretsmanager describe-secret --region "$AWS_REGION" --secret-id "$SECRET_NAME" \
    --query "Tags[?Key=='ManagedBy'].Value | [0]" --output text)"
  if [[ "$mark" != "$SAMPLE" && "${MERGE_INTO_UNTAGGED:-}" != "1" ]]; then
    die "secret $SECRET_NAME exists and is not tagged ManagedBy=$SAMPLE. If it is the factory's config secret, run again with MERGE_INTO_UNTAGGED=1 to set only the key $SECRET_KEY"
  fi
  current="$(aws secretsmanager get-secret-value --region "$AWS_REGION" --secret-id "$SECRET_NAME" --query SecretString --output text)"
  merged="$(KEY="$SECRET_KEY" python3 -c '
import json, os, sys
cur, tok = sys.stdin.read().split("\0", 1)
d = json.loads(cur or "{}")
if not isinstance(d, dict):
    sys.exit("the secret is not a JSON object")
d[os.environ["KEY"]] = tok
print(json.dumps(d))
' < <(printf '%s\0%s' "$current" "$TOKEN"))"
  current=""
  printf '%s' "$merged" | aws secretsmanager put-secret-value --region "$AWS_REGION" --secret-id "$SECRET_NAME" \
    --secret-string file:///dev/stdin --query ARN --output text >/dev/null
  merged=""
  echo "set key $SECRET_KEY in the existing secret"
elif grep -q ResourceNotFoundException "$work/sm.err"; then
  arn="$(printf '%s' "$TOKEN" \
    | KEY="$SECRET_KEY" python3 -c 'import json,os,sys; print(json.dumps({os.environ["KEY"]: sys.stdin.read()}))' \
    | aws secretsmanager create-secret --region "$AWS_REGION" --name "$SECRET_NAME" \
        --description "GitHub token for the Strands Factory (use_github), $GITHUB_REPO only" \
        --secret-string file:///dev/stdin --tags "Key=ManagedBy,Value=$SAMPLE" \
        --query ARN --output text)"
  echo "created secret $SECRET_NAME"
else
  die "could not read secret $SECRET_NAME: $(cat "$work/sm.err")"
fi
TOKEN=""

echo
echo "secret ARN: $arn"
echo "Revoke the token on github.com when you are done; it also expires on its own."
