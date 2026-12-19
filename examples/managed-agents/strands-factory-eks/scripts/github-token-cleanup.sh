#!/usr/bin/env bash
# Delete the secret github-token.sh made. It takes the same settings and derives the same
# name, strands-factory/<CLUSTER_NAME>/github-token, from github-token-common.sh.
#
#   ./scripts/github-token-cleanup.sh            # recoverable for 7 days
#   ./scripts/github-token-cleanup.sh --force    # deleted at once, no recovery
#
# It deletes the secret only when it carries ManagedBy=strands-factory-eks. A secret that is
# already gone, or already scheduled for deletion, counts as done. Revoke the token on
# github.com as well.
set -euo pipefail
set +x
# shellcheck source=github-token-common.sh
. "$(dirname "${BASH_SOURCE[0]}")/github-token-common.sh"

parse_flags "$@"
resolve_settings

case "$(secret_state)" in
  absent)
    say "secret $SECRET_NAME is already gone"
    exit 0 ;;
  deleting)
    say "secret $SECRET_NAME is already scheduled for deletion"
    [[ "$FORCE" -eq 0 ]] || say "to delete it at once, restore it with aws secretsmanager restore-secret and run this again with --force"
    exit 0 ;;
esac

secret_is_ours || die "secret $SECRET_NAME is not tagged ManagedBy=$SAMPLE; it belongs to something else, not deleting it"
if [[ "$FORCE" -eq 1 ]]; then
  aws secretsmanager delete-secret --region "$AWS_REGION" --secret-id "$SECRET_NAME" \
    --force-delete-without-recovery --query ARN --output text
  say "deleted $SECRET_NAME now, without recovery"
else
  when="$(aws secretsmanager delete-secret --region "$AWS_REGION" --secret-id "$SECRET_NAME" \
    --recovery-window-in-days 7 --query DeletionDate --output text)"
  say "scheduled $SECRET_NAME for deletion on $when; restore it before then with aws secretsmanager restore-secret"
fi
