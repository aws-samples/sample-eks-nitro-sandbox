#!/bin/bash
# Browser tools for the six coding CLIs (Claude Code, Codex, OpenCode, Pi, Oh My Pi, Kiro CLI), run by the
# entrypoint at every pod start, after the CLIs' own configuration is written. Two things:
#   1. The Playwright MCP server (/opt/rex/pw-mcp) in each CLI's own MCP configuration.
#   2. The terminal-browser skill in each CLI's skills folder, and the Rex skill for Kiro CLI.
# Idempotent, and it never replaces what is there: an MCP entry named playwright is added only when the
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
# `rex skill setup` has no Kiro CLI target, so its copy of the Rex skill goes to Kiro CLI's folder. Oh My Pi
# reads ~/.agents/skills.
[[ -d "$HOME/.agents/skills/rex" ]] && copy_skill "$HOME/.agents/skills/rex" "$HOME/.kiro/skills/rex"
exit 0
