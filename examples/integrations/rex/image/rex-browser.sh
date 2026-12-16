#!/bin/bash
# Browser tools for the six coding CLIs (Claude Code, Codex, OpenCode, Pi, Oh My Pi, Kiro CLI), run by the
# entrypoint at every pod start, after the CLIs' own configuration is written. Three things:
#   1. Removes the Playwright MCP entry that an earlier image wrote (the image no longer carries the server).
#   2. The terminal-browser skill in each CLI's skills folder, and the Rex skill for Kiro CLI.
#   3. The Playwright skills (playwright-cli, playwright-trace), which drive /usr/local/bin/playwright-cli.
# Idempotent. An MCP entry is removed only when it is exactly what the earlier image wrote (same fields, command
# /opt/rex/pw-mcp), so an entry the developer added or edited stays, and so does a file that is not JSON.
# Claude Code's, Oh My Pi's and Pi's files are on S3 Files (they hold the developer's own settings); the others
# are local. The skills: see below.
set -u
PW=/opt/rex/pw-mcp   # the command the earlier image gave every CLI's playwright MCP entry
TB="${TB:-/opt/terminal-browser}"
KEEP="${KEEP:-/workspace/.home}"
log() { echo "[rex-browser] $*"; }

# unmerge <file> <entry as the earlier image wrote it> <jq path to the entry>: deletes that entry when the file
# holds exactly it. A missing file, a file that is not JSON and any other entry are left as they are. The result
# replaces the file through a temporary file and a rename, with the original's mode.
unmerge() {
  local f="$(readlink -f "$1" 2>/dev/null)" want="$2" path="$3"
  [[ -s "$f" ]] && jq -e type "$f" >/dev/null 2>&1 || return 0
  jq -e --arg cmd "$PW" "getpath($path) == $want" "$f" >/dev/null 2>&1 || return 0
  local tmp; tmp="$(mktemp "$f.XXXXXX")" || return 0
  chmod --reference="$f" "$tmp" 2>/dev/null || { rm -f "$tmp"; return 0; }
  jq --arg cmd "$PW" "delpaths([$path])" "$f" >"$tmp" && mv "$tmp" "$f" && log "removed the Playwright MCP entry from $f" || rm -f "$tmp"
}

# --- the Playwright MCP entries an earlier image wrote ---------------------------------------------
# Claude Code (user scope, in CLAUDE_CONFIG_DIR). It shares a lock with rex-trust.sh, which edits the same file.
claude_cfg="${CLAUDE_CONFIG_DIR:?}/.claude.json"
mkdir -p "$CLAUDE_CONFIG_DIR"
( flock -w 5 9 || exit 0
  unmerge "$claude_cfg" '{type: "stdio", command: $cmd, args: [], env: {}}' '["mcpServers","playwright"]'
) 9>"$claude_cfg.rex-trust.lock"
# Codex: a table in config.toml, which is the developer's (the file may be a link into S3 Files). Only the exact lines
# the earlier image appended go, and only when the file is text and the block is not inside a multi-line string.
# shortcut: this is a text match, not a TOML parser; the quote check below covers the one way a block at the start
# of a line can sit inside a value. Upgrade to a parser if the pod ever needs to edit other tables.
codex_cfg="$(readlink -f "${HOME:?}/.codex/config.toml" 2>/dev/null)"
if [[ -f "$codex_cfg" ]]; then
  old=$'\n[mcp_servers.playwright]\ncommand = "'"$PW"$'"\nargs = []\n'
  txt="$(cat "$codex_cfg"; echo x)"; txt="${txt%x}"
  if [[ "$txt" == *"$old"* && "$(LC_ALL=C; echo ${#txt})" == "$(wc -c <"$codex_cfg")" ]]; then   # no NUL byte was dropped
    before="${txt%%"$old"*}"   # a triple quote anywhere before the block, even in a comment, may mean it is inside a string: leave the file
    if [[ "$before" != *'"""'* && "$before" != *"'''"* ]]; then
      tmp="$(mktemp "$codex_cfg.XXXXXX")" && chmod --reference="$codex_cfg" "$tmp" 2>/dev/null &&
        printf '%s' "${txt/"$old"/}" >"$tmp" && mv "$tmp" "$codex_cfg" && log "removed the Playwright MCP table from $codex_cfg" || { rm -f "$tmp"; log "could not edit $codex_cfg"; }
    fi
  fi
fi
unmerge "$HOME/.config/opencode/opencode.json" '{type: "local", command: [$cmd], enabled: true}' '["mcp","playwright"]'
unmerge "$HOME/.pi/agent/mcp.json" '{command: $cmd}' '["mcpServers","playwright"]'
unmerge "$KEEP/omp/agent/mcp.json" '{type: "stdio", command: $cmd, args: []}' '["mcpServers","playwright"]'
unmerge "$HOME/.kiro/settings/mcp.json" '{command: $cmd, args: [], env: {}}' '["mcpServers","playwright"]'
# The earlier image also turned Oh My Pi's own browser tool off in its overlay (PI_CONFIG_FILES). The
# entrypoint writes that overlay afresh at every start, so nothing is left to undo there.

# --- skills -------------------------------------------------------------------------------------
# copy_skill <from> <to>: the folder's files over the destination's, so an upgraded image refreshes them.
copy_skill() { [[ -d "$1" ]] && mkdir -p "$2" && cp -rf "$1/." "$2/" || log "could not copy $1 to $2"; }
if [[ -d "$TB/skills/default/terminal-browser" ]]; then
  # `terminal-browser setup` installs the skill for the CLIs it finds by their folders in HOME: Codex
  # (~/.codex) and a shared ~/.agents/skills, which OpenCode, Pi and Oh My Pi read.
  timeout 60 terminal-browser setup </dev/null >/dev/null 2>&1 || log "terminal-browser setup failed"
  # What setup does not reach: Claude Code reads CLAUDE_CONFIG_DIR, not ~/.claude; Kiro CLI has no setup entry.
  copy_skill "$TB/skills/default/terminal-browser" "$CLAUDE_CONFIG_DIR/skills/terminal-browser"
  copy_skill "$TB/skills/default/terminal-browser" "$HOME/.kiro/skills/terminal-browser"
  [[ -e "$HOME/.agents/skills/terminal-browser/SKILL.md" ]] ||
    copy_skill "$TB/skills/default/terminal-browser" "$HOME/.agents/skills/terminal-browser"
fi
# The Playwright skills (playwright-cli, playwright-trace) from the image, for all six CLIs: Claude Code reads
# CLAUDE_CONFIG_DIR/skills, Kiro CLI ~/.kiro/skills, and Codex, OpenCode, Pi and Oh My Pi the shared
# ~/.agents/skills. All three folders are on S3 Files. A folder the image put there carries a marker file with
# the image's skill version and a hash of its files: it is refreshed when the version changes, not copied again
# on a start with the same version, and left alone once its files differ from the hash (the developer edited
# it). A folder with no marker is the developer's own skill of that name and is never touched.
SK="${SK:-/opt/rex/skills}"
skill_hash() {  # every entry's type, path and link target, then the files' contents
  (cd "$1" && { find . -mindepth 1 ! -name .rex-image-skill -printf '%y %p -> %l\n' | LC_ALL=C sort
                find . -type f ! -name .rex-image-skill -print0 | sort -z | xargs -0 sha256sum; } | sha256sum | cut -d' ' -f1)
}
install_skill() {  # install_skill <name> <skills folder>
  local from="$SK/$1" to="$2/$1" ver mark tmp bak; ver="$(cat "$SK/VERSION" 2>/dev/null)"
  [[ -f "$from/SKILL.md" && -n "$ver" ]] || return 0
  if [[ -e "$to" ]]; then
    mark="$(cat "$to/.rex-image-skill" 2>/dev/null)"
    [[ -n "$mark" ]] || { log "$to is not the image's skill; left as it is"; return 0; }
    [[ "${mark%% *}" == "$ver" ]] && return 0
    [[ "${mark#* }" == "$(skill_hash "$to")" ]] || { log "$to was changed after the image installed it; left as it is"; return 0; }
  fi
  # Copied beside the destination and renamed over it; the old folder is moved aside first and put back if the rename
  # fails, so a failure leaves the old folder, not half of a new one or none.
  tmp="$2/.$1.rex-new"; bak="$2/.$1.rex-old"
  rm -rf "$tmp" "$bak"
  mkdir -p "$tmp" && cp -r "$from/." "$tmp/" && echo "$ver $(skill_hash "$tmp")" >"$tmp/.rex-image-skill" || { rm -rf "$tmp"; log "could not install $to"; return 0; }
  if [[ -e "$to" ]]; then mv "$to" "$bak" || { rm -rf "$tmp"; log "could not replace $to"; return 0; }; fi
  if mv "$tmp" "$to"; then rm -rf "$bak"; else rm -rf "$tmp"; [[ -e "$bak" ]] && mv "$bak" "$to"; log "could not install $to"; fi
}
for d in "$CLAUDE_CONFIG_DIR/skills" "$HOME/.kiro/skills" "$HOME/.agents/skills"; do
  for s in playwright-cli playwright-trace; do install_skill "$s" "$d"; done
done
# The agent-browser skill, the same way, from its own folder in the image with its own version (agent-browser's).
for d in "$CLAUDE_CONFIG_DIR/skills" "$HOME/.kiro/skills" "$HOME/.agents/skills"; do
  SK="${AB_SK:-/opt/rex/agent-browser-skills}" install_skill agent-browser "$d"
done
# `rex skill setup` has no Kiro CLI target, so its copy of the Rex skill goes to Kiro CLI's folder. Oh My Pi
# reads ~/.agents/skills.
[[ -d "$HOME/.agents/skills/rex" ]] && copy_skill "$HOME/.agents/skills/rex" "$HOME/.kiro/skills/rex"
exit 0
