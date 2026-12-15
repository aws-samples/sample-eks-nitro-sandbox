#!/bin/bash
# Kiro CLI always starts on its V3 agent. Run by the entrypoint at every pod start, after ~/.kiro/settings is linked.
# Without a saved engine, Kiro CLI 3.x asks a developer who has saved V2 sessions to "Continue with V3" or stay on
# V2 (Kiro CLI docs, "Choose an agent harness": https://kiro.dev/docs/cli/agent-harness/). The saved global
# setting chat.agentEngine = "v3" removes that prompt; `kiro-cli --v2` still runs V2 once. Only that one key is
# written into ~/.kiro/settings/cli.json (on S3 Files), so the developer's other settings stay. A file that is not
# JSON is left as it is.
# shortcut: the key is set at every start, so a developer's `kiro-cli settings chat.agentEngine v2` lasts until the
# pod restarts; keep V2 by removing this script's call from entrypoint.sh.
set -u
f="${HOME:?}/.kiro/settings/cli.json"
mkdir -p "$(dirname "$f")" || exit 0
[[ -s "$f" ]] || echo '{}' >"$f"
jq -e type "$f" >/dev/null 2>&1 || { echo "[rex-kiro-engine] $f is not JSON; left as it is"; exit 0; }
tmp="$(mktemp "$f.XXXXXX")" || exit 0
chmod --reference="$f" "$tmp" 2>/dev/null
jq '."chat.agentEngine" = "v3"' "$f" >"$tmp" && mv "$tmp" "$f" || rm -f "$tmp"
