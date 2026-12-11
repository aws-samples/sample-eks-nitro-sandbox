#!/bin/bash
# The developer's pod, as uid 1000 under tini:
#   start:   restore the Rex state from S3 Files (/workspace/.rex-data) into the local /data, prepare the
#            local HOME, then start sshd and the Rex server
#   SIGTERM: stop Rex and wait while it saves its sessions, copy /data back to S3 Files, exit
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

# --- restore -----------------------------------------------------------------------------------
if [[ -d "$SAVED" && -n "$(ls -A "$SAVED" 2>/dev/null)" ]]; then
  cp -a "$SAVED/." "$LIVE/"
  log "restored $(find "$LIVE" -type f | wc -l) files ($(du -sk "$LIVE" | cut -f1) KiB) from $SAVED"
else
  log "no saved state in $SAVED: first start"
fi
mkdir -p "$LIVE/rex" "$LIVE/ssh"
chmod 700 "$LIVE/rex" "$LIVE/ssh"
[[ -s "$LIVE/machine-id" ]] || tr -d - </proc/sys/kernel/random/uuid >"$LIVE/machine-id"
[[ -s "$LIVE/ssh/ssh_host_ed25519_key" ]] || ssh-keygen -q -t ed25519 -N '' -C rex -f "$LIVE/ssh/ssh_host_ed25519_key"
log "machine-id $(cat /etc/machine-id), host key $(ssh-keygen -lf "$LIVE/ssh/ssh_host_ed25519_key.pub" | cut -d' ' -f2)"

# --- the tools on PATH -------------------------------------------------------------------------
# The real directory of each tool, ahead of the mise shims, so a program Rex resumes is the file it
# finds on PATH. mise prints the same environment on every start of the same image.
mise env -s bash >"$HOME/.rex-pod-env"
# /opt/rex/shims comes first: its claude records Claude Code's folder trust, then runs the real one.
echo 'export PATH="/opt/rex/shims:$PATH"' >>"$HOME/.rex-pod-env"
. "$HOME/.rex-pod-env"
# A login shell (a Rex pane, an SSH login) resets PATH in /etc/profile; /etc/profile.d/rex-pod.sh
# reads this file again after that.

# --- HOME: local, with named configuration and session history kept on S3 Files ---------------
mkdir -p "$HOME/.ssh" "$REX_RUNTIME_DIR" "$HOME/.config" "$HOME/.local/share" "$HOME/.codex" \
  "$KEEP/claude" "$KEEP/pi/agent" "$KEEP/codex/sessions" "$KEEP/opencode" "$KEEP/kiro-cli" \
  /cache/xdg /tmp/kiro-sessions
chmod 700 "$REX_RUNTIME_DIR" "$HOME/.ssh"
link() { [[ -L "$2" ]] || ln -s "$1" "$2"; }
link "$KEEP/pi" "$HOME/.pi"                                     # Pi settings and sessions
link "$KEEP/codex/sessions" "$HOME/.codex/sessions"           # Codex conversations
link "$KEEP/opencode" "$HOME/.local/share/opencode"            # OpenCode sessions
link "$KEEP/kiro-cli" "$HOME/.local/share/kiro-cli"            # Kiro CLI sign-in
mkdir -p "$HOME/.kiro"; link /tmp/kiro-sessions "$HOME/.kiro/sessions"   # its session locks use hard links
# Claude Code and git take their directory or file from a variable (set in the image), so they write
# there directly rather than replace a link to a file.
[[ -e "$GIT_CONFIG_GLOBAL" ]] || : >"$GIT_CONFIG_GLOBAL"
# Gradle's per-project cache and build directories on local disk, not in the project on S3 Files.
mkdir -p "$GRADLE_USER_HOME/init.d"
cp /opt/rex/gradle/gradle.properties "$GRADLE_USER_HOME/gradle.properties"
cp /opt/rex/gradle/rex-build-dir.init.gradle.kts "$GRADLE_USER_HOME/init.d/"

# Each CLI on Amazon Bedrock, with the pod's EKS Pod Identity credentials and no key.
cat >"$HOME/.codex/config.toml" <<TOML
model = "$CODEX_MODEL"
model_provider = "amazon-bedrock"
# Codex's own command sandbox needs user namespaces, which the sandbox's guest kernel does not allow.
sandbox_mode = "danger-full-access"
check_for_update_on_startup = false
[tools]
web_search = false
[model_providers.amazon-bedrock.aws]
region = "$AWS_REGION"
TOML
mkdir -p "$HOME/.config/opencode"
cat >"$HOME/.config/opencode/opencode.json" <<JSON
{"\$schema": "https://opencode.ai/config.json", "model": "amazon-bedrock/$ANTHROPIC_MODEL", "autoupdate": false,
 "provider": {"amazon-bedrock": {"options": {"region": "$AWS_REGION"}}}}
JSON
# Pi's defaults and Claude Code's first-run choices, written once; the developer's own changes stay.
[[ -s "$KEEP/pi/agent/settings.json" ]] ||
  printf '{"defaultProvider": "amazon-bedrock", "defaultModel": "%s"}\n' "$ANTHROPIC_MODEL" >"$KEEP/pi/agent/settings.json"
[[ -s "$CLAUDE_CONFIG_DIR/.claude.json" ]] ||
  printf '{"hasCompletedOnboarding": true, "theme": "dark"}\n' >"$CLAUDE_CONFIG_DIR/.claude.json"
# Claude Code's workspace trust, recorded in its own config as projects["<path>"].hasTrustDialogAccepted.
# A record for /workspace covers the folders under it; a git repository is keyed on its own root, so
# rex-trust records each repository under /workspace too: here at start, and from the claude shim on PATH.
/opt/rex/rex-trust.sh
# Rex's hook for Claude Code, which reports the session so Rex can resume it. Idempotent.
rex skill setup --agent claude >/dev/null || log "rex skill setup failed"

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
  echo "AllowUsers rex1"
  echo "UsePAM no"
  echo "StrictModes no"
  echo "AllowTcpForwarding local"
  echo "X11Forwarding no"
  printf 'SetEnv'
  while IFS= read -r name; do
    [[ -n "${!name:-}" ]] && printf ' %s="%s"' "$name" "${!name}"
  done < <(compgen -e | grep -E '^(PATH|HOME|LANG|TMPDIR|XDG_CACHE_HOME|MISE_.*|GO.*|CARGO_.*|RUSTUP_.*|RUSTUP_TOOLCHAIN|JAVA_HOME|MAVEN_ARGS|GRADLE_USER_HOME|UV_.*|PIP_CACHE_DIR|PYTHONPYCACHEPREFIX|npm_config_cache|COREPACK_HOME|PLAYWRIGHT_BROWSERS_PATH|DOCKER_HOST|REX_.*|CLAUDE_.*|ANTHROPIC_MODEL|DISABLE_AUTOUPDATER|CODEX_MODEL|PI_SKIP_VERSION_CHECK|GIT_CONFIG_GLOBAL|AWS_REGION|AWS_DEFAULT_REGION|AWS_CONTAINER_CREDENTIALS_FULL_URI|AWS_CONTAINER_AUTHORIZATION_TOKEN_FILE)$' | sort)
  echo
} >/tmp/sshd_config
/usr/sbin/sshd -f /tmp/sshd_config -E /tmp/sshd.log || { log "sshd did not start"; cat /tmp/sshd.log; exit 1; }
log "sshd listening on 2222"

# --- save on SIGTERM ---------------------------------------------------------------------------
# Copy into a new directory and swap it in, so a copy cut short never replaces a good one. Copies
# without hard links and without Rex's per-process lock directories.
save() {
  local t=$(date +%s%N) new="$SAVED.new.$$"
  rm -rf "$new"; mkdir -p "$new"
  cp -a --no-preserve=links "$LIVE/." "$new/"
  find "$new" -depth -type d -name .locks -exec rm -rf {} + 2>/dev/null
  rm -rf "$SAVED.old"; [[ -d "$SAVED" ]] && mv "$SAVED" "$SAVED.old"
  mv "$new" "$SAVED" && rm -rf "$SAVED.old"
  log "saved $(find "$SAVED" -type f | wc -l) files to $SAVED in $(( ($(date +%s%N) - t) / 1000000 )) ms"
}

rex server run --state-dir "$LIVE/rex" &
REX=$!
log "Rex server started (pid $REX), $(ms) ms after the pod started"
on_term() {
  local t=$(date +%s%N)
  log "SIGTERM: stopping Rex so it saves its sessions"
  kill -TERM "$REX" 2>/dev/null; wait "$REX"; local rc=$?
  log "Rex exited with $rc after $(( ($(date +%s%N) - t) / 1000000 )) ms"
  save
  kill -TERM "$(cat /tmp/sshd.pid 2>/dev/null)" 2>/dev/null
  exit 0
}
trap on_term TERM INT
wait "$REX"; rc=$?
log "Rex stopped on its own with $rc"
save
exit "$rc"
