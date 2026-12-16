#!/bin/bash
# Web search for five of the six coding CLIs (Claude Code, Codex, OpenCode, Pi, Oh My Pi), run by the entrypoint at every pod
# start, after the CLIs' own configuration is written. REX_SEARCH_URL (set by the developer chart when web search is on) is the
# blueprint's search proxy, which signs for AgentCore Web Search; no key is in any file. Per CLI:
#   Claude Code, Oh My Pi, OpenCode  an MCP entry `websearch` in the CLI's own JSON config (OpenCode also turns its built-in
#                                    search, which needs a provider key, off; Claude Code also denies its built-in WebSearch,
#                                    which Bedrock does not run; the entrypoint turns Oh My Pi's built-in search off in its overlay)
#   Codex                            an MCP table in config.toml between two marker lines
#   Pi (no MCP client)               the web-search skill, which runs /usr/local/bin/web-search
# Kiro CLI keeps its own web_search: it loads an MCP entry but its model did not offer the tool (measured), so none is written.
# Idempotent. A developer's own entry or file is never changed: an entry is replaced or removed only while it points at a
# rex-search Service of the cluster (what this script writes), so one the developer wrote or edited stays, and so does a file
# that is not JSON. With REX_SEARCH_URL unset (web search off) the entries this script wrote are removed.
set -u
URL="${REX_SEARCH_URL:-}"
KEEP="${KEEP:-/workspace/.home}"
SK="${SK:-/opt/rex/websearch-skills}"
OURS='^http://rex-search\.[a-z0-9-]+\.svc\.cluster\.local/mcp$'
log() { echo "[rex-websearch] $*"; }
[[ -z "$URL" || "$URL" =~ $OURS ]] || { log "REX_SEARCH_URL is not a rex-search address; nothing written"; exit 0; }

# entry_sync <file> <jq path array> <entry as JSON, or "" to remove>: puts the entry in the JSON file when the path is empty,
# replaces it when it is one of ours, removes it when <entry> is empty and it is one of ours; anything else stays. The result
# replaces the file through a temporary file and a rename, with the original's mode. A link is followed.
entry_sync() {
  local f p="$2" want="$3" old new tmp
  f="$(realpath -m "$1" 2>/dev/null)" || return 0
  if [[ ! -e "$f" ]]; then
    [[ -n "$want" ]] || return 0
    mkdir -p "$(dirname "$f")" && echo '{}' >"$f" || { log "could not make $f"; return 0; }
  fi
  jq -e type "$f" >/dev/null 2>&1 || { log "$f is not JSON; left as it is"; return 0; }
  old="$(cat "$f")"
  new="$(jq --argjson p "$p" --argjson w "${want:-null}" --arg re "$OURS" '
      getpath($p) as $cur
      | ($cur | type == "object" and ((.url // "") | test($re))) as $ours
      | if $w == null then (if $ours then delpaths([$p]) else . end)
        elif $cur == null or $ours then setpath($p; $w)
        else . end' "$f" 2>/dev/null)" || { log "could not edit $f; left as it is"; return 0; }
  if [[ "$(jq -c . <<<"$old")" == "$(jq -c . <<<"$new")" ]]; then
    [[ -z "$want" ]] || jq -e --argjson p "$p" --argjson w "$want" 'getpath($p) != null and getpath($p) != $w' "$f" >/dev/null 2>&1 &&
      log "$f has its own entry at $(jq -c . <<<"$p"); left as it is"
    return 0
  fi
  tmp="$(mktemp "$f.XXXXXX")" || return 0
  chmod --reference="$f" "$tmp" 2>/dev/null || { rm -f "$tmp"; return 0; }
  printf '%s\n' "$new" >"$tmp" && mv "$tmp" "$f" && log "$([[ -n "$want" ]] && echo wrote || echo removed) the web search entry in $f" || rm -f "$tmp"
}
entry() {  # entry <file> <jq path array> <entry JSON for URL>: written when web search is on, removed when it is off
  entry_sync "$1" "$2" "$([[ -n "$URL" ]] && jq -nc --arg u "$URL" "$3")"
}

# Claude Code: user scope in CLAUDE_CONFIG_DIR, under the lock rex-trust.sh and rex-browser.sh take for the same file. Its own
# WebSearch is denied, so the model does not reach for a tool that returns nothing on Bedrock. The deny entry stays when
# web search is turned off: without this proxy that tool does not work either.
cl="${CLAUDE_CONFIG_DIR:?}"
mkdir -p "$cl"
( flock -w 5 9 || exit 0
  entry "$cl/.claude.json" '["mcpServers","websearch"]' '{type: "http", url: $u}'
) 9>"$cl/.claude.json.rex-trust.lock"
if [[ -n "$URL" ]]; then
  cs="$(readlink -f "$cl/settings.json")"
  [[ -e "$cs" ]] || echo '{}' >"$cs" 2>/dev/null
  if jq -e '(.permissions // {}) | type == "object" and ((.deny // []) | type == "array")' "$cs" >/dev/null 2>&1; then
    if ! jq -e '(.permissions.deny // []) | index("WebSearch")' "$cs" >/dev/null; then
      tmp="$(mktemp "$cs.XXXXXX")" && chmod --reference="$cs" "$tmp" 2>/dev/null &&
        jq '.permissions.deny = ((.permissions.deny // []) + ["WebSearch"])' "$cs" >"$tmp" && mv "$tmp" "$cs" ||
        { rm -f "${tmp:-}"; log "could not edit $cs"; }
    fi
  else
    log "$cs is not JSON, or its permissions are not what this script edits; left as it is"
  fi
fi

# OpenCode: a remote MCP server, and `websearch: false` (removes its built-in search, which asks for a provider and a key)
# unless the developer set that key. Its config is the developer's (the folder is a link into S3 Files).
oc="$HOME/.config/opencode/opencode.json"
entry "$oc" '["mcp","websearch"]' '{type: "remote", url: $u, enabled: true}'
if [[ -n "$URL" ]]; then
  oc_real="$(readlink -f "$oc")"
  if [[ -f "$oc_real" ]] && jq -e 'type == "object" and (has("websearch") | not)' "$oc_real" >/dev/null 2>&1; then
    tmp="$(mktemp "$oc_real.XXXXXX")" && chmod --reference="$oc_real" "$tmp" 2>/dev/null &&
      jq '.websearch = false' "$oc_real" >"$tmp" && mv "$tmp" "$oc_real" || { rm -f "${tmp:-}"; log "could not edit $oc_real"; }
  fi
fi

# Oh My Pi: an MCP entry in its user-level file.
entry "$KEEP/omp/agent/mcp.json" '["mcpServers","websearch"]' '{type: "http", url: $u}'

# Codex: config.toml is the developer's (a link to S3 Files). The table is between two marker lines that are written again at
# every start; a [mcp_servers.websearch] the developer wrote outside them is left alone, and then no block is added.
# shortcut: a text match, not a TOML parser (like rex-browser.sh); upgrade to a parser if the pod ever edits other tables.
codex_cfg="$(readlink -f "$HOME/.codex/config.toml" 2>/dev/null)"
if [[ -f "$codex_cfg" ]]; then
  s="$(grep -c '^# >>> rex-pod-websearch:' "$codex_cfg")"; e="$(grep -c '^# <<< rex-pod-websearch <<<' "$codex_cfg")"
  if [[ "$s" == "$e" && "$s" -le 1 ]] &&
     { [[ "$s" == 0 ]] || [[ "$(grep -n '^# >>> rex-pod-websearch:' "$codex_cfg" | cut -d: -f1)" -lt "$(grep -n '^# <<< rex-pod-websearch <<<' "$codex_cfg" | cut -d: -f1)" ]]; }; then
    cur="$(cat "$codex_cfg"; echo x)"; cur="${cur%x}"
    rest="$(awk '/^# >>> rex-pod-websearch:/{s=1;next} /^# <<< rex-pod-websearch <<</{s=0;next} !s' "$codex_cfg"; echo x)"; rest="${rest%x}"
    want="$rest"
    if [[ -n "$URL" ]]; then
      if grep -q '^[[:space:]]*\[mcp_servers\.websearch[].]' <<<"$rest"; then
        log "$codex_cfg has its own [mcp_servers.websearch]; left as it is"
      else
        case "$rest" in ''|*$'\n\n') sep= ;; *$'\n') sep=$'\n' ;; *) sep=$'\n\n' ;; esac
        want="$rest$sep# >>> rex-pod-websearch: web search through the blueprint's search proxy; written again at every start, edit outside these lines >>>"$'\n'"[mcp_servers.websearch]"$'\n'"url = \"$URL\""$'\n'"# <<< rex-pod-websearch <<<"$'\n'
      fi
    fi
    # A file with a NUL byte (bash would drop it), or with an unclosed multi-line string, is left as it is.
    if [[ "$want" != "$cur" ]]; then
      if [[ "$(LC_ALL=C; echo ${#cur})" == "$(wc -c <"$codex_cfg")" && $(( $(grep -o '"""' <<<"$rest" | wc -l) % 2 )) == 0 && $(( $(grep -o "'''" <<<"$rest" | wc -l) % 2 )) == 0 ]]; then
        tmp="$(mktemp "$codex_cfg.XXXXXX")" && chmod --reference="$codex_cfg" "$tmp" 2>/dev/null &&
          printf '%s' "$want" >"$tmp" && mv "$tmp" "$codex_cfg" && log "updated the web search table in $codex_cfg" || { rm -f "${tmp:-}"; log "could not edit $codex_cfg"; }
      else
        log "$codex_cfg has a NUL byte or an unclosed multi-line string; left as it is"
      fi
    fi
  else
    log "$codex_cfg has an unmatched rex-pod-websearch marker line; it stays as it is"
  fi
fi

# Pi has no MCP client: the web-search skill, with the same marker file as rex-browser.sh's skills (the image's version and
# a hash of its files). A folder with no marker is the developer's own skill of that name and is never touched; one the
# developer edited is left as it is. With web search off the skill is removed under the same two rules.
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
  tmp="$2/.$1.rex-new"; bak="$2/.$1.rex-old"
  rm -rf "$tmp" "$bak"
  mkdir -p "$tmp" && cp -r "$from/." "$tmp/" && echo "$ver $(skill_hash "$tmp")" >"$tmp/.rex-image-skill" || { rm -rf "$tmp"; log "could not install $to"; return 0; }
  if [[ -e "$to" ]]; then mv "$to" "$bak" || { rm -rf "$tmp"; log "could not replace $to"; return 0; }; fi
  if mv "$tmp" "$to"; then rm -rf "$bak"; else rm -rf "$tmp"; [[ -e "$bak" ]] && mv "$bak" "$to"; log "could not install $to"; fi
}
remove_skill() {  # remove_skill <name> <skills folder>: only a folder the image installed and nobody edited
  local to="$2/$1" mark; mark="$(cat "$to/.rex-image-skill" 2>/dev/null)"
  [[ -n "$mark" && "${mark#* }" == "$(skill_hash "$to")" ]] && rm -rf "$to" && log "removed the $1 skill from $2"
  return 0
}
pi_skills="$HOME/.pi/agent/skills"
if [[ -n "$URL" ]]; then mkdir -p "$pi_skills" && install_skill web-search "$pi_skills"; else remove_skill web-search "$pi_skills"; fi
exit 0
