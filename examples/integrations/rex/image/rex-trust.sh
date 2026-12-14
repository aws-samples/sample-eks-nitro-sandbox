#!/bin/bash
# Record Claude Code's workspace trust for the developer's folders, so Claude Code opens straight to
# its prompt instead of asking "Do you trust the files in this folder?". Claude Code keeps trust in its
# own config file as projects["<path>"].hasTrustDialogAccepted (Claude Code docs, "Configure
# permissions", What runs before you trust a folder). A record for a folder covers the folders below
# it, except a git repository, which is keyed on its own root.
#   rex-trust.sh          /workspace and every git repository up to three levels below it (pod start)
#   rex-trust.sh <dir>    the git repository that holds <dir>, when it is under /workspace (shims/claude)
# Writes only when a record is missing, under a lock, through a temporary file and a rename.
set -u
cfg="${CLAUDE_CONFIG_DIR:?}/.claude.json"
want=()
if [[ $# == 0 ]]; then
  want=(/workspace)
  while IFS= read -r root; do want+=("$root"); done < <(
    find /workspace -mindepth 1 -maxdepth 3 \( -path /workspace/.home -o -path /workspace/.rex-data \) -prune \
      -o -name .git -printf '%h\n' 2>/dev/null)
else
  case "$1" in /workspace | /workspace/*) ;; *) exit 0 ;; esac
  root="$(git -C "$1" rev-parse --show-toplevel 2>/dev/null)" || exit 0
  case "$root" in /workspace/*) want=("$root") ;; *) exit 0 ;; esac
fi
[[ -s "$cfg" ]] || printf '{}\n' >"$cfg"
missing="$(jq -r --args '[$ARGS.positional[] as $p | select(.projects[$p].hasTrustDialogAccepted != true) | $p] | .[]' \
  "${want[@]}" <"$cfg" 2>/dev/null)" || exit 0
[[ -n "$missing" ]] || exit 0
(
  flock -w 5 9 || exit 0
  tmp="$cfg.rex-trust.$$"
  mapfile -t add <<<"$missing"
  jq --args 'reduce $ARGS.positional[] as $p (.; .projects[$p].hasTrustDialogAccepted = true)' "${add[@]}" \
    <"$cfg" >"$tmp" && mv "$tmp" "$cfg"
  rm -f "$tmp"
) 9>"$cfg.rex-trust.lock"
