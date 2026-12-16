#!/bin/bash
# The developer's pod, as uid 1000 under tini:
#   start:   restore the Rex state from S3 Files (/workspace/.rex-data) into the local /data, prepare the
#            local HOME, then start sshd and the Rex server
#   SIGTERM: stop Rex and wait while it saves its sessions, copy /data back to S3 Files (without
#            Rex's uploads folder), exit
# Rex keeps its state on local disk because it makes one hard link in it, which S3 Files does not
# support. A stop that is not graceful (node failure, out of memory, force delete) loses what changed
# in the state since the pod started; the workspace itself is on S3 Files and is not affected.
set -u
SAVED=/workspace/.rex-data      # the copy on S3 Files
LIVE=/data                      # the live state, on a local emptyDir
KEEP=/workspace/.home           # the configuration and session history that persist
log() { echo "[rex-pod $(date -u +%H:%M:%S)] $*"; }
T0=$(date +%s%N)
ms() { echo $(( ($(date +%s%N) - T0) / 1000000 )); }
# The pod has terminationGracePeriodSeconds 60: up to REX_STOP_SECONDS for Rex to save its sessions,
# then up to SAVE_SECONDS for the whole save to S3 Files: 50 s at most.
REX_STOP_SECONDS=30 SAVE_SECONDS=20
REX=""
# copy_state <from> <to>: the state without Rex's uploads folder (rex/uploads), where a file dropped
# onto a pane lands. Uploads are not kept: a large one would make the save run past its deadline.
copy_state() {
  find "$1" -mindepth 1 -maxdepth 1 ! -name rex -exec cp -a --no-preserve=links -t "$2/" -- {} + || return 1
  [[ -d "$1/rex" ]] || return 0
  mkdir -p -m 700 "$2/rex" &&
    find "$1/rex" -mindepth 1 -maxdepth 1 ! -name uploads -exec cp -a --no-preserve=links -t "$2/rex/" -- {} +
}
# A SIGTERM before the Rex server runs has nothing new to save: the saved copy stays as it is.
trap 'log "SIGTERM before the Rex server started: nothing to save"; exit 0' TERM INT

# --- restore -----------------------------------------------------------------------------------
# A save that stopped between its two renames leaves only $SAVED.old: that is the last good copy.
# Put it back under its own name first, so the next save, which removes $SAVED.old, cannot remove it.
if [[ ! -e "$SAVED" && -d "$SAVED.old" ]]; then
  mv "$SAVED.old" "$SAVED" || { log "could not move $SAVED.old back to $SAVED; stopping"; exit 1; }
  log "the last save stopped between its renames; $SAVED.old is $SAVED again"
fi
SAVED_FROM="$SAVED"
# Only an absent $SAVED is a first start. One that is there must be a readable directory, not a
# symbolic link (the copy below does not follow one), with something in it; anything else stops the
# pod, rather than start empty and let the next save replace it.
if [[ -e "$SAVED_FROM" || -L "$SAVED_FROM" ]]; then
  [[ -d "$SAVED_FROM" && ! -L "$SAVED_FROM" ]] ||
    { log "$SAVED_FROM is not a directory; stopping, it is left as it is"; exit 1; }
  saved_any="$(find "$SAVED_FROM" -mindepth 1 -maxdepth 1 -printf x -quit)" ||
    { log "could not read $SAVED_FROM; stopping, the saved copy is unchanged"; exit 1; }
  [[ -n "$saved_any" ]] || { log "$SAVED_FROM is empty; stopping, it is left as it is"; exit 1; }
fi
if [[ -d "$SAVED_FROM" ]]; then
  # A partial restore must not start a server whose next save would replace the good copy.
  # Copy what is inside the saved copy, not the directory itself: $LIVE is the root of an emptyDir
  # owned by root, and the user may write into it but not set its times, so `cp -a "$SAVED_FROM/."` fails.
  copy_state "$SAVED_FROM" "$LIVE" ||
    { log "could not restore $SAVED_FROM; stopping, the saved copy is unchanged"; exit 1; }
  log "restored $(find "$LIVE" -type f | wc -l) files ($(du -sk "$LIVE" | cut -f1) KiB) from $SAVED_FROM"
else
  log "no saved state in $SAVED: first start"
fi
mkdir -p "$LIVE/rex" "$LIVE/ssh" "$LIVE/kiro-sessions"
chmod 700 "$LIVE/rex" "$LIVE/ssh" "$LIVE/kiro-sessions"
[[ -s "$LIVE/machine-id" ]] || tr -d - </proc/sys/kernel/random/uuid >"$LIVE/machine-id"
[[ -s "$LIVE/ssh/ssh_host_ed25519_key" ]] || ssh-keygen -q -t ed25519 -N '' -C rex -f "$LIVE/ssh/ssh_host_ed25519_key"
log "machine-id $(cat /etc/machine-id), host key $(ssh-keygen -lf "$LIVE/ssh/ssh_host_ed25519_key.pub" | cut -d' ' -f2)"

# --- the tools on PATH -------------------------------------------------------------------------
# The real directory of each tool, ahead of the mise shims, so a program Rex resumes is the file it
# finds on PATH. mise prints the same environment on every start of the same image.
# The developer's global mise config (MISE_GLOBAL_CONFIG_FILE) is read here, so its folder exists first.
mkdir -p "$KEEP/config/mise" 2>/dev/null || log "could not make $KEEP/config/mise: mise use -g will not persist"
# A global config the developer broke (a TOML error, a tool that cannot resolve) must not stop the pod: mise
# then runs without it, with a warning, and the file is left as it is for the developer to repair.
# Rust: the image's rustup proxies (cargo, rustc, ...) are in /opt/rustup-cargo/bin, read-only, and mise finds the
# toolchain through its cargo_home setting. The image sets MISE_CARGO_HOME=/cache/cargo, so CARGO_HOME (the crate
# registry, which cargo add, build and install write) is a folder the developer can write, in every shim and
# every shell. The proxies are linked into its bin folder, because mise looks for rustup there; the toolchain
# itself stays read-only. CARGO_INSTALL_ROOT keeps `cargo install` out of this folder.
# A path that is not a link (a file the developer put there) is left alone.
if [[ -x /opt/rustup-cargo/bin/rustup ]] && mkdir -p "$CARGO_HOME/bin"; then
  for p in /opt/rustup-cargo/bin/*; do
    [[ -L "$CARGO_HOME/bin/${p##*/}" || ! -e "$CARGO_HOME/bin/${p##*/}" ]] && ln -sfn "$p" "$CARGO_HOME/bin/${p##*/}" ||
      log "$CARGO_HOME/bin/${p##*/} is not a link; left as it is"
  done
else
  log "could not link the rustup proxies into $CARGO_HOME/bin: cargo will not start"
fi
mise env -s bash >"$HOME/.rex-pod-env"
if [[ ! -s "$HOME/.rex-pod-env" ]]; then
  log "mise printed no environment; trying without $MISE_GLOBAL_CONFIG_FILE, which is left as it is"
  export MISE_GLOBAL_CONFIG_FILE="$HOME/.mise-config-ignored.toml"
  mise env -s bash >"$HOME/.rex-pod-env" || log "mise env failed again; PATH has the image's shims only"
fi
# /opt/rex/shims comes first: its claude and kiro-cli record the folder trust, then run the real one.
echo 'export PATH="/opt/rex/shims:$PATH"' >>"$HOME/.rex-pod-env"
# What the developer installs (npm -g, pip --user, go install, cargo install) lands in ~/.local/bin,
# on S3 Files. It comes last, so a tool the image has is not replaced by one of the same name.
echo 'case ":$PATH:" in *":$HOME/.local/bin:"*) ;; *) export PATH="$PATH:$HOME/.local/bin" ;; esac' >>"$HOME/.rex-pod-env"
. "$HOME/.rex-pod-env"
# A login shell (a Rex pane, an SSH login) resets PATH in /etc/profile; /etc/profile.d/rex-pod.sh
# reads this file again after that.

# --- HOME: local, with named configuration and session history kept on S3 Files ---------------
mkdir -p "$REX_RUNTIME_DIR" "$HOME/.config" "$HOME/.local/share" "$HOME/.codex" \
  "$KEEP/claude" "$KEEP/pi/agent" "$KEEP/omp/agent" "$KEEP/codex/sessions" "$KEEP/opencode" "$KEEP/kiro-cli" \
  /cache/xdg/omp "$XDG_STATE_HOME/omp"
# Oh My Pi uses $XDG_CACHE_HOME/omp and $XDG_STATE_HOME/omp only when the folder exists, so they are
# made here: its caches and its runtime state (run/daemon, where it makes a hard link, logs, terminal
# breadcrumbs) stay on local disk, and only its settings and sessions go to S3 Files.
# omp's first start asks whether to copy what it finds in Claude Code's config (CLAUDE_CONFIG_DIR) into
# its own, and the question takes the first keys typed into the pane. The pod answers it: omp reads its
# own settings only. omp keeps the answer in its state, which is local, so it is written on every start.
[[ -e "$XDG_STATE_HOME/omp/foreign-config-reviewed" ]] ||
  date -u +%FT%TZ >"$XDG_STATE_HOME/omp/foreign-config-reviewed"
chmod 700 "$REX_RUNTIME_DIR"
link() { [[ -L "$2" ]] || ln -s "$1" "$2"; }
# persist <name> <path> [mode]: <path> becomes a link to $KEEP/<name>, a folder made when absent. A real
# folder already at <path> (an empty one the image or an earlier step made) is replaced by the link only
# when it is empty; one with files in it is left as it is and logged. Nothing in $KEEP is changed.
persist() {
  local d="$KEEP/$1" p="$2"
  [[ -d "$d" ]] || mkdir -p -m "${3:-755}" "$d" || { log "could not make $d; $p stays local"; return 0; }
  [[ -L "$p" ]] && return 0
  if [[ -d "$p" ]]; then rmdir "$p" 2>/dev/null || { log "$p has files in it; it stays local"; return 0; }; fi
  [[ -e "$p" ]] && { log "$p is not a folder; it stays local"; return 0; }
  mkdir -p "$(dirname "$p")" && ln -s "$d" "$p"
}
# persist_file <name> <path>: the same for one file. The first time, the file takes what the pod's copy holds (the
# image's .bashrc); after that $KEEP/<name> is the developer's, and the pod's copy is only the link.
persist_file() {
  local f="$KEEP/$1" p="$2"
  [[ -e "$f" ]] || { mkdir -p "$(dirname "$f")" && { [[ -f "$p" && ! -L "$p" ]] && cp -p "$p" "$f" || : >"$f"; }; } ||
    { log "could not make $f; $p stays local"; return 0; }
  [[ -L "$p" ]] && return 0
  [[ -f "$p" ]] && { rm -f "$p" || return 0; }
  [[ -e "$p" ]] || ln -s "$f" "$p"
}
link "$KEEP/pi" "$HOME/.pi"                                     # Pi settings and sessions
link "$KEEP/opencode" "$HOME/.local/share/opencode"            # OpenCode sessions
link "$KEEP/kiro-cli" "$HOME/.local/share/kiro-cli"            # Kiro CLI sign-in
link "$KEEP/codex/sessions" "$HOME/.codex/sessions"           # Codex conversations
# Kiro CLI's conversations: its session locks use hard links, which S3 Files does not support, so they
# live in the Rex state ($LIVE, local disk), which is restored at start and saved to S3 Files on SIGTERM.
# shortcut: saved only on a graceful stop, within SAVE_SECONDS with the rest of the state; move them to
# S3 Files if Kiro CLI stops using hard links.
mkdir -p "$HOME/.kiro"; link "$LIVE/kiro-sessions" "$HOME/.kiro/sessions"
# What the developer sets up or installs, kept on S3 Files: each CLI's skills and settings, the
# developer's own shell files and SSH files, and the folders the install tools write to. Each CLI's
# generated files (below) are written into these, never over what the developer put there.
for n in skills prompts rules memories; do persist "codex/$n" "$HOME/.codex/$n"; done
persist_file codex/config.toml "$HOME/.codex/config.toml"
# The hook `rex skill setup` adds; Codex keeps its approval in config.toml. An empty hooks.json makes Codex warn, so a
# new one starts as {}.
[[ -e "$KEEP/codex/hooks.json" ]] || { mkdir -p "$KEEP/codex" && echo '{}' >"$KEEP/codex/hooks.json"; } 2>/dev/null || :
persist_file codex/hooks.json "$HOME/.codex/hooks.json"
for n in skills agents steering prompts; do persist "kiro/$n" "$HOME/.kiro/$n"; done
persist kiro/settings "$HOME/.kiro/settings" 700
/opt/rex/rex-kiro-engine.sh                                      # Kiro CLI starts on V3 without asking
persist agents "$HOME/.agents"                                  # the skills folder shared by OpenCode, Pi, Oh My Pi, Codex
persist config/opencode "$HOME/.config/opencode"
# gh keeps its sign-in in GH_CONFIG_DIR (= $KEEP/config/gh, the folder ~/.config/gh links to): hosts.yml, mode 0600, because the pod
# has no keyring for gh to use. The folder is made 0700 before the link below can make it with the default mode.
mkdir -p -m 700 "$KEEP/config/gh" && chmod 700 "$KEEP/config/gh" || log "could not make $KEEP/config/gh with mode 700: the gh sign-in folder may be readable by others"
for n in gh git uv pip; do persist "config/$n" "$HOME/.config/$n"; done
for n in bin lib; do persist "local/$n" "$HOME/.local/$n"; done # npm -g, pip --user, go install, cargo install
# npm removes an empty bin folder when the last global package goes, which would leave ~/.local/bin a dangling link.
for n in bin lib; do [[ -e "$KEEP/local/$n/.keep" ]] || : >"$KEEP/local/$n/.keep" 2>/dev/null || :; done
# bun add -g (BUN_INSTALL_GLOBAL_DIR, BUN_INSTALL_BIN in the Dockerfile) puts its packages in ~/.local/lib and its
# commands in ~/.local/bin, so they persist with npm -g; its cache stays local.
# `uv tool install` does not persist: uv's tool folder (~/.local/share/uv) is local, and with UV_TOOL_DIR on S3 Files
# uv fails ("Too many links": it makes a hard link to place its files), so its link in ~/.local/bin then points at nothing.
# pipx keeps its venvs in PIPX_HOME (= $KEEP/pipx, set in the Dockerfile) and its commands in ~/.local/bin, so a tool installed
# with pipx persists. With PIPX_HOME set, pipx also puts its logs and its `pipx run` cache under it: both go to /cache, so
# no cache is on S3 Files. A venv's python is a link into /opt/mise, so after an image with another Python it needs
# `pipx reinstall-all`.
mkdir -p "$KEEP/pipx"
if mkdir -p /cache/pipx/logs /cache/pipx/cache; then
  [[ -e "$KEEP/pipx/logs" || -L "$KEEP/pipx/logs" ]] || ln -s /cache/pipx/logs "$KEEP/pipx/logs"   # a folder a developer's pipx already made there stays
  [[ -e "$KEEP/pipx/.cache" || -L "$KEEP/pipx/.cache" ]] || ln -s /cache/pipx/cache "$KEEP/pipx/.cache"
else
  log "could not make /cache/pipx: pipx keeps its logs and cache in $KEEP/pipx"
fi
persist ssh "$HOME/.ssh" 700                                    # known_hosts, the developer's keys; the pod's keys are in /data and /etc/rex
chmod 700 "$KEEP/ssh" 2>/dev/null
persist_file dotfiles/bashrc "$HOME/.bashrc"
persist_file dotfiles/profile "$HOME/.profile"
persist_file dotfiles/bash_history "$HOME/.bash_history"
# Claude Code and git take their directory or file from a variable (set in the image), so they write
# there directly rather than replace a link to a file.
[[ -e "$GIT_CONFIG_GLOBAL" ]] || : >"$GIT_CONFIG_GLOBAL"
# git asks gh for the token of github.com, as `gh auth setup-git` sets it up, but without the empty entry that command adds
# first (it would reset every other helper). One write, only when no helper for that host is set at any level (system,
# the developer's git config, a variable), so a helper of their own, or one set earlier, is never changed or doubled.
for h in https://github.com https://gist.github.com; do
  git config --get-all "credential.$h.helper" >/dev/null 2>&1 ||
    git config --global --add "credential.$h.helper" '!gh auth git-credential' ||
    log "could not add the gh credential helper for $h"
done
# Maven's settings.xml (mirrors, credentials) is the developer's, kept on S3 Files; the repository stays on
# local disk (MAVEN_ARGS). An empty settings.xml is a Maven error, so the first start seeds a valid one that
# only says what it is for. A file that is there is never changed.
mkdir -p "$HOME/.m2"
if [[ ! -e "$KEEP/m2/settings.xml" ]]; then
  mkdir -p "$KEEP/m2" && cat >"$KEEP/m2/settings.xml" <<'XML' 2>/dev/null || :
<?xml version="1.0" encoding="UTF-8"?>
<!-- Your Maven user settings, kept on S3 Files. Add mirrors, servers and profiles here. -->
<settings xmlns="http://maven.apache.org/SETTINGS/1.2.0"/>
XML
fi
[[ -s "$KEEP/m2/settings.xml" ]] && persist_file m2/settings.xml "$HOME/.m2/settings.xml"
# Gradle's caches live on local disk (GRADLE_USER_HOME). Its user gradle.properties and init.d folder are the
# developer's, kept on S3 Files. The pod adds two things. Its property goes between two marker lines that are written
# again at every start; the developer's lines outside them stay, and a file whose markers are not one matched pair
# is left as it is. Its init script, which puts each project's build directory on local disk instead of
# <project>/build on S3 Files, is written again only while the file in init.d still starts with the pod's marker
# line, so a copy the developer edited (marker line removed) or a file of that name that is not the pod's stays.
mkdir -p "$GRADLE_USER_HOME"
persist gradle/init.d "$GRADLE_USER_HOME/init.d"
persist_file gradle/gradle.properties "$GRADLE_USER_HOME/gradle.properties"
mkdir -p "$GRADLE_USER_HOME/init.d"
gi="$GRADLE_USER_HOME/init.d/rex-build-dir.init.gradle.kts"
if [[ ! -L "$gi" ]] && { [[ ! -e "$gi" ]] || [[ "$(head -n1 "$gi" 2>/dev/null)" == "$(head -n1 /opt/rex/gradle/rex-build-dir.init.gradle.kts)" ]]; }; then
  cp /opt/rex/gradle/rex-build-dir.init.gradle.kts "$gi"
else
  log "$gi is not the pod's file; it stays as it is"
fi
gp="$(readlink -f "$GRADLE_USER_HOME/gradle.properties")"
[[ -n "$gp" && -d "${gp%/*}" ]] || gp="$GRADLE_USER_HOME/gradle.properties.local"   # a link that leads nowhere: a local file, which Gradle does not read
[[ -f "$gp" ]] || : >"$gp"
gs="$(grep -c '^# >>> rex-pod' "$gp")"; ge="$(grep -c '^# <<< rex-pod' "$gp")"
if [[ "$gs" == "$ge" && "$gs" -le 1 ]] && { [[ "$gs" == 0 ]] || [[ "$(grep -n '^# >>> rex-pod' "$gp" | cut -d: -f1)" -lt "$(grep -n '^# <<< rex-pod' "$gp" | cut -d: -f1)" ]]; }; then
  { awk '/^# >>> rex-pod/{s=1;next} /^# <<< rex-pod/{s=0;next} !s' "$gp"
    echo '# >>> rex-pod: the pod'"'"'s property; written again at every start, edit outside these lines >>>'
    cat /opt/rex/gradle/gradle.properties
    echo '# <<< rex-pod <<<'; } >"$gp.new" && mv "$gp.new" "$gp"
  rm -f "$gp.new"
else
  log "$gp has an unmatched rex-pod marker line; it stays as it is"
fi

# Each CLI calls the blueprint's AI gateway (REX_GATEWAY_URL, inside the cluster) by model name. The pod
# has no AWS credentials, and no CLI holds a model key: the gateway reads none of the placeholder
# values below; the gateway removes the key header and signs with its own role. Claude Code takes
# ANTHROPIC_BASE_URL from the environment (the Sandbox). The other CLIs get two providers: `gateway`
# (Anthropic Messages API, the Claude names) and `gateway-gpt` (OpenAI Responses API, the GPT names).
# They use the short names, so a family that moves to a newer model needs no change here.
for v in REX_GATEWAY_URL ANTHROPIC_BASE_URL ANTHROPIC_MODEL CODEX_MODEL; do
  [[ -n "${!v:-}" ]] || { log "$v is not set; the Sandbox sets it (charts/rex-developer/templates/sandbox.yaml)"; exit 1; }
done
G="$REX_GATEWAY_URL"
# Codex's config.toml is the developer's (a link to $KEEP/codex/config.toml). The pod owns only these: on
# the first start the file is written whole; later the keys below are added when the file has none,
# and the gateway's provider table, between two marker lines, is written again at every start. The
# developer's own keys, tables and comments, and the trust and MCP tables other scripts add, stay.
codex_cfg="$HOME/.codex/config.toml"
codex_block() { cat <<TOML
# >>> rex-pod: the gateway provider; written again at every start, edit outside these lines >>>
[model_providers.agentgateway]
name = "The blueprint's AI gateway"
base_url = "$G/v1"
wire_api = "responses"
# <<< rex-pod <<<
TOML
}
# codex_top <key> <line>: add the top-level key when the file has none before its first table.
codex_top() {
  awk -v k="$1" '/^[[:space:]]*\[/ {exit} $0 ~ "^[[:space:]]*" k "[[:space:]]*=" {f=1} END {exit !f}' "$codex_cfg" && return 0
  { printf '%s\n' "$2"; cat "$codex_cfg"; } >"$codex_cfg.new" && cat "$codex_cfg.new" >"$codex_cfg"; rm -f "$codex_cfg.new"
}
# codex_table <header> <text>: append the table when the file has no table of that name.
codex_table() { grep -qxF "[$1]" "$codex_cfg" || printf '\n%s\n' "$2" >>"$codex_cfg"; }
if [[ ! -s "$codex_cfg" ]]; then
  cat >"$codex_cfg" <<TOML
model = "$CODEX_MODEL"
model_provider = "agentgateway"
# Codex's own command sandbox needs user namespaces, which the sandbox's guest kernel does not allow.
sandbox_mode = "danger-full-access"
check_for_update_on_startup = false
TOML
  codex_block >>"$codex_cfg"
else
  codex_top model "model = \"$CODEX_MODEL\""
  codex_top model_provider 'model_provider = "agentgateway"'
  codex_top sandbox_mode 'sandbox_mode = "danger-full-access"'
  codex_top check_for_update_on_startup 'check_for_update_on_startup = false'
  if grep -qF '# >>> rex-pod:' "$codex_cfg"; then
    BLOCK="$(codex_block)" awk '/^# >>> rex-pod:/ {print ENVIRON["BLOCK"]; skip=1; next} /^# <<< rex-pod <<</ {skip=0; next} !skip' \
      "$codex_cfg" >"$codex_cfg.new" && cat "$codex_cfg.new" >"$codex_cfg"; rm -f "$codex_cfg.new"
  elif ! grep -qxF '[model_providers.agentgateway]' "$codex_cfg"; then
    printf '\n' >>"$codex_cfg"; codex_block >>"$codex_cfg"
  else
    log "config.toml has its own [model_providers.agentgateway]; left as it is"
  fi
fi
codex_table tools '[tools]
web_search = false'
# Codex offers to move gpt-5.6-terra and gpt-5.6-luna to a newer model on its first start, and the
# offer takes the first Enter typed into the pane. The gateway does not serve those models, so the
# offer is recorded as seen. To move a family, change charts/rex-platform/values.yaml instead.
codex_table notice.model_migrations '[notice.model_migrations]
"gpt-5.6-terra" = "gpt-6-sol"
"gpt-5.6-luna" = "gpt-6-luna"'
# OpenCode's opencode.json is the developer's (the folder is a link to $KEEP/config/opencode). The pod's
# values go in with jq: the developer's own top-level keys win, the gateway's two providers are the
# pod's, and every other provider and every other key stays.
oc="$HOME/.config/opencode/opencode.json"
[[ -s "$oc" ]] || echo '{}' >"$oc"
if jq --argjson bp "$(cat <<JSON
{"\$schema": "https://opencode.ai/config.json", "model": "gateway/$ANTHROPIC_MODEL",
 "small_model": "gateway/haiku", "autoupdate": false, "share": "disabled",
 "provider": {"gateway": {"npm": "@ai-sdk/anthropic", "name": "AI gateway",
   "options": {"baseURL": "$G/v1", "apiKey": "not-a-key"},
   "models": {"opus": {"name": "opus"}, "sonnet": {"name": "sonnet"}, "haiku": {"name": "haiku"}}},
  "gateway-gpt": {"npm": "@ai-sdk/openai", "name": "AI gateway, GPT",
   "options": {"baseURL": "$G/v1", "apiKey": "not-a-key"},
   "models": {"terra": {"name": "terra"}, "luna": {"name": "luna"}, "astra": {"name": "astra"}, "gpt-5.4": {"name": "gpt-5.4"}}}}}
JSON
)" '. as $u | ($bp * $u) | .provider = (($u.provider // {}) * $bp.provider)' "$oc" >"$oc.new"; then
  cat "$oc.new" >"$oc"
else
  log "OpenCode's opencode.json is not JSON; left as it is"
fi
rm -f "$oc.new"
# Pi and Oh My Pi: their model files are written on every start (these files are the blueprint's).
# Their other settings stay.
cat >"$KEEP/pi/agent/models.json" <<JSON
{"providers": {"gateway": {"baseUrl": "$G", "api": "anthropic-messages", "apiKey": "not-a-key",
  "models": [{"id": "opus"}, {"id": "sonnet"}, {"id": "haiku"}]},
 "gateway-gpt": {"baseUrl": "$G/v1", "api": "openai-responses", "apiKey": "not-a-key",
  "models": [{"id": "terra"}, {"id": "luna"}, {"id": "astra"}, {"id": "gpt-5.4"}]}}}
JSON
pi_settings="$KEEP/pi/agent/settings.json"
[[ -s "$pi_settings" ]] || echo '{}' >"$pi_settings"
if jq --arg m "$ANTHROPIC_MODEL" '.defaultProvider = "gateway" | .defaultModel = $m' "$pi_settings" >"$pi_settings.new"; then
  mv "$pi_settings.new" "$pi_settings"
else
  rm -f "$pi_settings.new"; log "Pi's settings.json is not JSON; left as it is"
fi
cat >"$KEEP/omp/agent/models.yml" <<YAML
# Written by the pod's entrypoint on every start.
providers:
  gateway:
    baseUrl: $G
    api: anthropic-messages
    auth: apiKey
    apiKey: ANTHROPIC_AUTH_TOKEN
    models:
      - {id: opus}
      - {id: sonnet}
      - {id: haiku}
  gateway-gpt:
    baseUrl: $G/v1
    api: openai-responses
    auth: apiKey
    apiKey: ANTHROPIC_AUTH_TOKEN
    models:
      - {id: terra}
      - {id: luna}
      - {id: astra}
      - {id: gpt-5.4}
YAML
# An overlay (PI_CONFIG_FILES, set in the image) that every omp process reads above the developer's own
# config.yml: each model role uses a gateway name, so no role reaches for a provider the pod cannot use.
mkdir -p "$(dirname "$PI_CONFIG_FILES")"
cat >"$PI_CONFIG_FILES" <<YAML
modelRoles:
  default: gateway/$ANTHROPIC_MODEL
  smol: gateway/haiku
  slow: gateway/opus
  plan: gateway/opus
update:
  auto: false
startup:
  setupWizard: false   # its first step asks for a provider sign-in; the gateway needs none
YAML
# With the search proxy on, omp's own web_search (a third-party service, and the tool it prefers) is off, so it uses the proxy's.
[[ -z "${REX_SEARCH_URL:-}" ]] || printf 'web_search:\n  enabled: false\n' >>"$PI_CONFIG_FILES"
[[ -s "$CLAUDE_CONFIG_DIR/.claude.json" ]] ||
  printf '{"hasCompletedOnboarding": true, "theme": "dark"}\n' >"$CLAUDE_CONFIG_DIR/.claude.json"
# Claude Code's workspace trust, recorded in its own config as projects["<path>"].hasTrustDialogAccepted.
# A record for /workspace covers the folders under it; a git repository is keyed on its own root, so
# rex-trust records each repository under /workspace too: here at start, and from the claude shim on PATH.
/opt/rex/rex-trust.sh
# Rex's skill, which teaches a coding CLI the rex commands (open a pane beside it, read another pane's
# screen, start a dev server in a tab), and Rex's hook for Claude Code, which reports the session so Rex
# can resume it. Claude Code's are in CLAUDE_CONFIG_DIR on S3 Files; OpenCode and Pi read the shared
# ~/.agents/skills, which Codex reads too. Codex's own hook is left out: Codex asks the developer to
# approve a new hook, and its settings are local, so it would ask again in every new pod. Idempotent.
rex skill setup --agent claude --agent opencode --agent pi >/dev/null || log "rex skill setup failed"
# The browser tools: drops the Playwright MCP entries an earlier image wrote, and installs the terminal-browser skill, the Playwright skills and the Rex skill for Kiro CLI.
/opt/rex/rex-browser.sh
# Web search: each CLI's entry for the blueprint's search proxy (REX_SEARCH_URL), or the removal of the ones this wrote when it is off.
/opt/rex/rex-websearch.sh

# --- sshd on 2222, key-only, as this user ------------------------------------------------------
# An SSH shell does not inherit the container's environment, so the variables the tools need are
# passed to it with SetEnv.
{
  echo "Port 2222"
  echo "HostKey $LIVE/ssh/ssh_host_ed25519_key"
  echo "PidFile /tmp/sshd.pid"
  echo "AuthorizedKeysFile /etc/rex/ssh/authorized_keys"
  echo "PasswordAuthentication no"
  echo "KbdInteractiveAuthentication no"
  echo "PermitRootLogin no"
  echo "AllowUsers $(id -un)"
  echo "UsePAM no"
  echo "StrictModes no"
  echo "AllowTcpForwarding local"
  echo "X11Forwarding no"
  # Each value goes inside double quotes on one line of sshd_config, so a value holding a quote, a
  # backslash or a control character (a newline would start a new directive) is left out, and logged.
  printf 'SetEnv'
  while IFS= read -r name; do
    value="${!name:-}"
    [[ -n "$value" ]] || continue
    if [[ "$value" == *[[:cntrl:]\"\\]* ]]; then
      log "not passing $name to SSH shells: its value holds a quote, a backslash or a control character" >&2
      continue
    fi
    printf ' %s="%s"' "$name" "$value"
  done < <(compgen -e | grep -E '^(PATH|HOME|LANG|TMPDIR|XDG_CACHE_HOME|XDG_STATE_HOME|MISE_.*|GO.*|CARGO_.*|RUSTUP_.*|RUSTUP_TOOLCHAIN|JAVA_HOME|MAVEN_ARGS|GRADLE_USER_HOME|UV_.*|PIP_CACHE_DIR|PYTHONPYCACHEPREFIX|npm_config_cache|npm_config_prefix|pnpm_config_store_dir|BUN_.*|YARN_.*|PLAYWRIGHT_BROWSERS_PATH|TERMINAL_BROWSER_NO_TELEMETRY|ELECTRON_DISABLE_SANDBOX|DOCKER_HOST|REX_.*|CLAUDE_.*|ANTHROPIC_MODEL|ANTHROPIC_BASE_URL|ANTHROPIC_AUTH_TOKEN|DISABLE_AUTOUPDATER|CODEX_MODEL|PI_SKIP_VERSION_CHECK|PI_CONFIG_FILES|PI_CONFIG_DIR|GIT_CONFIG_GLOBAL|GH_CONFIG_DIR|PIPX_HOME|PIPX_BIN_DIR)$' | sort)
  echo
} >/tmp/sshd_config
/usr/sbin/sshd -f /tmp/sshd_config -E /tmp/sshd.log || { log "sshd did not start"; cat /tmp/sshd.log; exit 1; }
log "sshd listening on 2222"

# --- save on SIGTERM ---------------------------------------------------------------------------
# Copy into a new directory, without hard links, Rex's uploads and its per-process lock directories,
# and only when that copy is complete swap it in. Any step that fails leaves the previous copy in place.
save() {
  local t=$(date +%s%N) new="$SAVED.new"
  fail() { rm -rf "$new"; log "save failed: $1; the previous copy in $SAVED is unchanged"; return 1; }
  rm -rf "$new" && mkdir -p "$new" || { fail "could not prepare $new"; return 1; }
  copy_state "$LIVE" "$new" || { fail "the copy failed"; return 1; }
  find "$new" -depth -type d -name .locks -exec rm -rf {} + || { fail "could not drop the lock directories"; return 1; }
  rm -rf "$SAVED.old" || { fail "could not remove $SAVED.old"; return 1; }
  if [[ -d "$SAVED" ]]; then mv "$SAVED" "$SAVED.old" || { fail "could not move the previous copy aside"; return 1; }; fi
  if ! mv "$new" "$SAVED"; then
    [[ -d "$SAVED.old" ]] && mv "$SAVED.old" "$SAVED"
    rm -rf "$new"; log "save failed: could not put the new copy in place; the previous copy is back"; return 1
  fi
  rm -rf "$SAVED.old"
  log "saved $(find "$SAVED" -type f | wc -l) files to $SAVED in $(( ($(date +%s%N) - t) / 1000000 )) ms"
}
# The whole save, every step of it, within SAVE_SECONDS: at the deadline timeout sends KILL to the
# save's process group, so no step that stays in that group (cp, find, rm and mv all do) outlives it. Stopping it at any point keeps a
# complete copy: the previous one in $SAVED, or in $SAVED.old between the two renames, which the next
# start moves back.
export -f log save copy_state
export SAVED LIVE
save_within() {
  local rc=0
  timeout -s KILL "$SAVE_SECONDS" bash -c save || rc=$?
  if (( rc == 124 || rc == 137 )); then
    log "save did not finish within $SAVE_SECONDS s and was stopped; the last complete copy is kept"
  fi
  return "$rc"
}

on_term() {
  local t=$(date +%s%N) waited=0 rc
  [[ -n "$REX" ]] || { log "SIGTERM before the Rex server started: nothing to save"; exit 0; }
  log "SIGTERM: stopping Rex so it saves its sessions"
  kill -TERM "$REX" 2>/dev/null
  while kill -0 "$REX" 2>/dev/null && (( waited < REX_STOP_SECONDS * 5 )); do sleep 0.2; waited=$((waited + 1)); done
  if kill -0 "$REX" 2>/dev/null; then
    # A server that did not finish saving is not copied: the previous copy is the better one.
    kill -KILL "$REX" 2>/dev/null
    log "Rex did not stop within $REX_STOP_SECONDS s; not saving, the previous copy in $SAVED is unchanged"
    exit 1
  fi
  wait "$REX"; rc=$?
  log "Rex exited with $rc after $(( ($(date +%s%N) - t) / 1000000 )) ms"
  save_within; rc=$?
  kill -TERM "$(cat /tmp/sshd.pid 2>/dev/null)" 2>/dev/null
  exit "$rc"
}
trap on_term TERM INT
rex server run --state-dir "$LIVE/rex" &
REX=$!
log "Rex server started (pid $REX), $(ms) ms after the pod started"
wait "$REX"; rc=$?
log "Rex stopped on its own with $rc"
save_within
exit "$rc"
