#!/usr/bin/env bash
# Store the Strands Factory's GitHub token (the one use_github writes with) in AWS Secrets
# Manager. You supply only the token: the script names, creates or updates, and tags the secret.
#
#   ./scripts/github-token.sh                       # prompts for the token, shows nothing
#   <password-manager-cli> | ./scripts/github-token.sh   # or reads it from a pipe
#
# The secret is strands-factory/<CLUSTER_NAME>/github-token (github-token-common.sh holds the
# template). It holds {"STRANDLY_GITHUB_TOKEN": "<token>"}, the key the factory's config
# reads. It is created when missing, its value is replaced when present, and it is tagged
# ManagedBy=strands-factory-eks and project=<PROJECT_TAG>. An existing secret without the
# ManagedBy tag is left alone. Only the secret's ARN goes to standard output.
#
# Settings, from a flag, the environment or .env in this folder, in that order:
#   --account AWS_ACCOUNT_ID   the account; the script stops on any other
#   --region  AWS_REGION       the Region of the secret
#   --cluster CLUSTER_NAME     names the secret
#   --repo    GITHUB_REPO      owner/repo, the one repository the token may write to
#   --secret-name SECRET_NAME  replaces the whole secret name
#   PROJECT_TAG                the project tag's value (default strands-factory-demo)
# AWS_PROFILE is optional; without it the AWS CLI uses its default credential chain.
#
# The token never goes on a command line, into a file, into the shell history or onto the
# screen: it is read with read -rs (or from the pipe) and reaches curl and the AWS CLI only on
# standard input.
set -euo pipefail
set +x
# shellcheck source=github-token-common.sh
. "$(dirname "${BASH_SOURCE[0]}")/github-token-common.sh"

parse_flags "$@"
[[ "$FORCE" -eq 0 ]] || die "--force is for github-token-cleanup.sh"
resolve_settings
[[ -n "${GITHUB_REPO:-}" ]] || die "GITHUB_REPO is not set; use --repo, the environment or .env"
[[ "$GITHUB_REPO" =~ ^[A-Za-z0-9-]+/[A-Za-z0-9._-]+$ ]] || die "GITHUB_REPO must look like owner/repo"
command -v curl >/dev/null 2>&1 || die "missing command: curl"

TOKEN=""
work="$(mktemp -d)"
trap 'TOKEN=""; rm -rf "$work"' EXIT

state="$(secret_state)"
if [[ "$state" == deleting ]]; then
  die "secret $SECRET_NAME is scheduled for deletion; restore it with aws secretsmanager restore-secret --secret-id $SECRET_NAME, or wait until it is gone"
fi
if [[ "$state" == present ]] && ! secret_is_ours; then
  die "secret $SECRET_NAME exists and is not tagged ManagedBy=$SAMPLE; it belongs to something else. Give another --secret-name"
fi

if [[ -t 0 ]]; then
  cat >&2 <<EOF

Make the token on github.com first:

  1. Sign in to github.com as the account the factory writes as.
  2. Open Settings, then Developer settings, then Personal access tokens, then Fine-grained tokens.
  3. Choose Generate new token.
  4. Expiration: a short one, such as 7 days.
  5. Resource owner: ${GITHUB_REPO%%/*}.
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
  echo >&2
else
  IFS= read -r TOKEN || true
fi
TOKEN="${TOKEN%$'\r'}"
[[ -n "$TOKEN" ]] || die "no token was given"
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
say "token login: $login, expires: ${expiry:-not reported}"

repo_out="$(gh_get "/repos/$GITHUB_REPO" "$work/repo.h")" || die "could not read $GITHUB_REPO"
repo_ok="$(python3 -c '
import json, sys
d = json.load(sys.stdin)
p = d.get("permissions") or {}
print("ok" if d.get("full_name") and p.get("push") else "no-write" if d.get("full_name") else "no-access")
' <<<"$repo_out" 2>/dev/null || echo no-access)"
case "$repo_ok" in
  ok)       say "repository access: $GITHUB_REPO, write allowed" ;;
  no-write) die "the token can read $GITHUB_REPO but not write to it; give it Contents: Read and write" ;;
  *)        die "the token cannot see $GITHUB_REPO; pick it under Repository access" ;;
esac

value() { printf '%s' "$TOKEN" | KEY="$SECRET_KEY" python3 -c 'import json,os,sys; print(json.dumps({os.environ["KEY"]: sys.stdin.read()}))'; }

if [[ "$state" == present ]]; then
  arn="$(value | aws secretsmanager put-secret-value --region "$AWS_REGION" --secret-id "$SECRET_NAME" \
    --secret-string file:///dev/stdin --query ARN --output text)"
  aws secretsmanager tag-resource --region "$AWS_REGION" --secret-id "$SECRET_NAME" \
    --tags "Key=ManagedBy,Value=$SAMPLE" "Key=project,Value=$PROJECT_TAG"
  say "updated the value of $SECRET_NAME"
else
  arn="$(value | aws secretsmanager create-secret --region "$AWS_REGION" --name "$SECRET_NAME" \
    --description "GitHub token for the Strands Factory (use_github), $GITHUB_REPO only" \
    --secret-string file:///dev/stdin --tags "Key=ManagedBy,Value=$SAMPLE" "Key=project,Value=$PROJECT_TAG" \
    --query ARN --output text)"
  say "created $SECRET_NAME"
fi
TOKEN=""
say "revoke the token on github.com when you are done; it also expires on its own"
echo "$arn"
