#!/bin/bash
# Browser tools for the six coding CLIs (Claude Code, Codex, OpenCode, Pi, Oh My Pi, Kiro CLI), run by the
# entrypoint at every pod start, after the CLIs' own configuration is written. Two things:
#   1. The Playwright MCP server (/opt/rex/pw-mcp) in each CLI's own MCP configuration.
#   2. The terminal-browser skill in each CLI's skills folder, and the Rex skill for Kiro CLI.
# Idempotent, and it never replaces what is there (the Playwright skills: see below): an MCP entry named playwright is added only when the
# file has none, a file that is not JSON is left as it is, and a skill folder is refreshed from the
# image's copy. Claude Code's and Oh My Pi's files and Pi's are on S3 Files (they hold the developer's
# own settings); the others are local and written again at every start.
set -u
PW=/opt/rex/pw-mcp
TB="${TB:-/opt/terminal-browser}"
KEEP="${KEEP:-/workspace/.home}"
log() { echo "[rex-browser] $*"; }

# merge <file> <jq program>: the program edits the file's JSON (a missing or empty file is {}); the
# result replaces the file through a temporary file and a rename.
merge() {
  local f="$1"; shift
  mkdir -p "$(dirname "$f")" || return 0
  [[ -s "$f" ]] || echo '{}' >"$f"
  jq -e type "$f" >/dev/null 2>&1 || { log "$f is not JSON; left as it is"; return 0; }
  local tmp; tmp="$(mktemp "$f.XXXXXX")" || return 0
  # The temporary file takes the original's mode, so a 0600 settings file stays 0600 after the rename.
  chmod --reference="$f" "$tmp" 2>/dev/null
  jq --arg cmd "$PW" "$@" "$f" >"$tmp" && mv "$tmp" "$f" || rm -f "$tmp"
}

# --- Playwright MCP -----------------------------------------------------------------------------
# Claude Code (user scope, in CLAUDE_CONFIG_DIR). It shares a lock with rex-trust.sh, which edits the same file.
claude_cfg="${CLAUDE_CONFIG_DIR:?}/.claude.json"
mkdir -p "$CLAUDE_CONFIG_DIR"
( flock -w 5 9 || exit 0
  merge "$claude_cfg" '.mcpServers.playwright //= {type: "stdio", command: $cmd, args: [], env: {}}'
) 9>"$claude_cfg.rex-trust.lock"
# Codex: a table in config.toml, which the entrypoint writes afresh at every start.
codex_cfg="${HOME:?}/.codex/config.toml"
grep -qxF '[mcp_servers.playwright]' "$codex_cfg" 2>/dev/null ||
  printf '\n[mcp_servers.playwright]\ncommand = "%s"\nargs = []\n' "$PW" >>"$codex_cfg"
# OpenCode: .mcp in its global config.
merge "$HOME/.config/opencode/opencode.json" '.mcp.playwright //= {type: "local", command: [$cmd], enabled: true}'
# Pi (~/.pi is a link to the developer's settings on S3 Files), Oh My Pi (PI_CONFIG_DIR, also on S3 Files) and Kiro CLI
# (global scope): .mcpServers in each one's mcp.json.
merge "$HOME/.pi/agent/mcp.json" '.mcpServers.playwright //= {command: $cmd}'
merge "$KEEP/omp/agent/mcp.json" '.mcpServers.playwright //= {type: "stdio", command: $cmd, args: []}'
merge "$HOME/.kiro/settings/mcp.json" '.mcpServers.playwright //= {command: $cmd, args: [], env: {}}'
# Oh My Pi skips an MCP server named playwright while its own browser tool is on (`browser.enabled`, on by
# default; its docs: mcp-config.md, "A browser MCP server is configured but never loads"). The pod turns
# that tool off in omp's overlay (PI_CONFIG_FILES, which the entrypoint writes afresh at every start), so
# omp uses the same Playwright server as the other CLIs. The developer's own config.yml is not touched.
if [[ -n "${PI_CONFIG_FILES:-}" ]] && mkdir -p "$(dirname "$PI_CONFIG_FILES")"; then
  grep -qx 'browser:' "$PI_CONFIG_FILES" 2>/dev/null ||
    printf 'browser:\n  enabled: false   # omp skips the Playwright MCP server while its own browser tool is on\n' >>"$PI_CONFIG_FILES"
fi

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
