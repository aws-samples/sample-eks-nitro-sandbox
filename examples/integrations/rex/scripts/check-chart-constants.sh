#!/usr/bin/env bash
# No cluster, no AWS. Fails when the blueprint's old user name is still anywhere, when the home
# directory the chart mounts differs from the HOME the image sets, or when a login shell no longer opens in /workspace.
#   ./scripts/check-chart-constants.sh [blueprint folder]     # default: this blueprint
set -euo pipefail
DIR="$(cd "${1:-$(dirname "${BASH_SOURCE[0]}")/..}" && pwd)"
rc=0
fail() { echo "FAIL: $*" >&2; rc=1; }

# 1. The old user name. The pattern is held in a variable so this file does not match itself.
old='rex''1'
if hits="$(grep -rnI --exclude-dir=images --exclude="$(basename "${BASH_SOURCE[0]}")" -- "$old" "$DIR")"; then
  fail "the old user name '$old' is still used:"; echo "$hits" >&2
fi

# 2. HOME in the image, and the chart's one home constant, which the rendered Sandbox mounts.
image_home="$(sed -n 's/^ENV HOME=\([^ ]*\)$/\1/p' "$DIR/image/Dockerfile")"
chart_home="$(sed -n 's/.*define "rex.home" -}}\(.*\){{- end.*/\1/p' "$DIR/charts/rex-developer/templates/_helpers.tpl")"
[[ -n "$image_home" ]] || fail "image/Dockerfile has no line 'ENV HOME=<path>' on its own"
[[ -n "$chart_home" ]] || fail "charts/rex-developer/templates/_helpers.tpl has no rex.home constant"
[[ "$image_home" == "$chart_home" ]] ||
  fail "the image's HOME ($image_home) is not the chart's rex.home ($chart_home)"
if command -v helm >/dev/null; then
  rendered="$(helm template dev1 "$DIR/charts/rex-developer" -f "$DIR/charts/rex-developer/ci/lint-values.yaml" 2>&1)" ||
    fail "helm template of the developer chart failed: $rendered"
  grep -q "{name: home, mountPath: ${chart_home}}" <<<"$rendered" ||
    fail "the rendered Sandbox does not mount the home volume at the chart's rex.home ($chart_home)"
  # 10. terminal-browser keeps its frames in /dev/shm, which is 64 MiB in a container unless the pod mounts its own.
  [[ "$(grep -c '{name: shm, mountPath: /dev/shm}' <<<"$rendered")" == 2 ]] &&
    grep -q '{name: shm, emptyDir: {medium: Memory, sizeLimit: 1Gi}}' <<<"$rendered" &&
    grep -qF '["chmod", "01777", "/tmp", "/dev/shm"]' <<<"$rendered" ||
    fail "the rendered Sandbox does not give the rex container a 1Gi in-memory /dev/shm with mode 1777"
else
  fail "helm is not installed; it renders the developer chart for this check"
fi

# 3. Nothing else in the image, the chart, the scripts or deploy/ spells a home directory: HOME is written
# once in the Dockerfile and once as the chart constant; everything else derives from $HOME or the
# constant. The page (README.md) names the path as prose for the reader and is not checked here.
if hits="$(grep -rnI '/home/' "$DIR/image" "$DIR/charts" "$DIR/scripts" "$DIR/deploy" \
    --exclude="$(basename "${BASH_SOURCE[0]}")" | grep -v -e ':ENV HOME=' -e 'define "rex.home"')"; then
  fail "a home directory is spelled out a second time:"; echo "$hits" >&2
fi
# 4. Logins and panes open in /workspace. Run image/profile.sh (copied to /etc/profile.d by the Dockerfile) with
# /workspace pointed at a scratch folder: a shell that starts in HOME must end in it, one that starts
# elsewhere (rex new --cwd DIR) must stay where it is.
profile="$DIR/image/profile.sh"
grep -q 'profile.sh /etc/profile.d/rex-pod.sh' "$DIR/image/Dockerfile" ||
  fail "the Dockerfile no longer installs image/profile.sh as /etc/profile.d/rex-pod.sh"
scratch="$(mktemp -d)"; trap 'rm -r "$scratch"' EXIT
mkdir -p "$scratch/ws" "$scratch/home" "$scratch/other"
sed "s#/workspace#$scratch/ws#g" "$profile" >"$scratch/profile.sh"
for sh in sh bash; do
  got="$(cd "$scratch/home" && HOME="$scratch/home" "$sh" -c '. "$1"; pwd -P' _ "$scratch/profile.sh")"
  [[ "$got" == "$(cd "$scratch/ws" && pwd -P)" ]] || fail "$sh: a login shell that starts in HOME does not open in /workspace (opened in $got)"
  got="$(cd "$scratch/other" && HOME="$scratch/home" "$sh" -c '. "$1"; pwd -P' _ "$scratch/profile.sh")"
  [[ "$got" == "$(cd "$scratch/other" && pwd -P)" ]] || fail "$sh: a shell started in another folder was moved to $got"
done

# 5. Kiro CLI stays in the image, with its sign-in kept on S3 Files: the Dockerfile installs it pinned and
# checked, the entrypoint links its data folder (the sign-in is in data.sqlite3 there) under the
# developer's settings, and init.lua has a rule that resumes it (section 11).
df="$DIR/image/Dockerfile"; ep="$DIR/image/entrypoint.sh"
grep -q '^ARG KIRO_CLI_VERSION=' "$df" && grep -q 'sha256sum -c' "$df" && grep -q 'install .*/usr/local/bin/' "$df" &&
  grep -q 'kiro-cli --version' "$df" || fail "the Dockerfile no longer installs a pinned, checked kiro-cli into /usr/local/bin"
grep -q '^ARG KIRO_CLI_SHA256_AMD64=[0-9a-f]\{64\}$' "$df" && grep -q '^ARG KIRO_CLI_SHA256_ARM64=[0-9a-f]\{64\}$' "$df" ||
  fail "the Dockerfile has no SHA-256 for kiro-cli on both architectures"
grep -q 'link "\$KEEP/kiro-cli" "\$HOME/.local/share/kiro-cli"' "$ep" ||
  fail "the entrypoint no longer links kiro-cli's data folder to \$KEEP/kiro-cli"
# 6. Codex's folder trust: rex-trust.sh at pod start adds one trusted [projects] table per folder.
scratch2="$scratch/codex"; mkdir -p "$scratch2/home/.codex" "$scratch2/ws/repo/.git" "$scratch2/cl"
: >"$scratch2/home/.codex/config.toml"
sed "s#/workspace#$scratch2/ws#g" "$DIR/image/rex-trust.sh" >"$scratch2/rex-trust.sh"
for _ in 1 2; do HOME="$scratch2/home" CLAUDE_CONFIG_DIR="$scratch2/cl" bash "$scratch2/rex-trust.sh" || true; done
for p in "$scratch2/ws" "$scratch2/ws/repo"; do
  [[ "$(grep -xF -A1 "[projects.\"$p\"]" "$scratch2/home/.codex/config.toml" | grep -v '^--$' | tr '\n' '|')" \
      == "[projects.\"$p\"]|trust_level = \"trusted\"|" ]] ||
    fail "rex-trust.sh does not record Codex trust exactly once for $p"
done
# 7. Kiro CLI's workspace trust: the start run writes ~/.kiro/workspace-roots/<first 16 hex of sha256 of the
# folder>/permissions.yaml for /workspace and each repository, keeps an existing file, and the kiro-cli shim
# (a link to claude-shim.sh) records the folder it is started in.
scratch3="$scratch/kiro"; mkdir -p "$scratch3/home" "$scratch3/ws/repo/.git" "$scratch3/ws/repo/sub" "$scratch3/cl"
sed "s#/workspace\([^-]\|\$\)#$scratch3/ws\1#g" "$DIR/image/rex-trust.sh" >"$scratch3/rex-trust.sh"
for _ in 1 2; do HOME="$scratch3/home" CLAUDE_CONFIG_DIR="$scratch3/cl" bash "$scratch3/rex-trust.sh" || true; done
HOME="$scratch3/home" bash "$scratch3/rex-trust.sh" --kiro "$scratch3/ws/repo/sub" || true
[[ "$(printf %s /workspace | sha256sum | cut -c1-16)" == c52ddf65534b7b46 ]] || fail "sha256sum does not give Kiro's root hash for /workspace"
for p in "$scratch3/ws" "$scratch3/ws/repo" "$scratch3/ws/repo/sub"; do
  f="$scratch3/home/.kiro/workspace-roots/$(printf %s "$p" | sha256sum | cut -c1-16)/permissions.yaml"
  [[ "$(cat "$f" 2>/dev/null)" == $'rules: []\nworkspaceTrusted: true' ]] || fail "rex-trust.sh does not record Kiro CLI trust for $p"
done
[[ "$(find "$scratch3/home/.kiro/workspace-roots" -name permissions.yaml | wc -l)" == 3 ]] || fail "rex-trust.sh wrote Kiro CLI trust for another folder"
grep -q 'ln -s claude /opt/rex/shims/kiro-cli' "$df" && grep -q 'kiro-cli) /opt/rex/rex-trust.sh --kiro' "$DIR/image/claude-shim.sh" ||
  fail "the kiro-cli shim is not installed or does not record the folder trust"

mutate() {  # mutate <file> <sed expression>: prints the path of a mutated copy
  local m; m="$(mktemp "$scratch/mut.XXXXXX")"; sed "$2" "$1" >"$m"; cmp -s "$1" "$m" && { echo "mutant did not change $1" >&2; return 1; }; echo "$m"
}
# 8. Browser tools: rex-browser.sh drops the Playwright MCP entries an earlier image wrote for the six CLIs, and gives
# them the terminal-browser skill on every start. The image no longer carries the MCP server. Run it on a scratch
# HOME that holds the earlier image's entries beside the developer's own settings: the entries it wrote go,
# an entry that differs (the developer's own or an edited one) stays, a file that is not JSON stays, a mode stays,
# the second run changes nothing, and the skills land in each CLI's folder. Then the Dockerfile and entrypoint wiring.
scratch4="$scratch/browser"; keep="$scratch4/keep"
mkdir -p "$scratch4/home/.codex" "$scratch4/home/.config/opencode" "$scratch4/home/.kiro/settings" "$scratch4/home/.pi/agent" \
  "$scratch4/home/.agents/skills/rex" "$scratch4/cl" "$keep/omp/agent" "$scratch4/tb/skills/default/terminal-browser" "$scratch4/nobin"
# A stub terminal-browser first on PATH, so the run does not depend on one installed on this machine; it does
# nothing, so the skill folders below come from rex-browser.sh's own copies.
printf '#!/bin/sh\nexit 0\n' >"$scratch4/nobin/terminal-browser"; chmod +x "$scratch4/nobin/terminal-browser"
echo 'rex skill' >"$scratch4/home/.agents/skills/rex/SKILL.md"
echo 'tb skill' >"$scratch4/tb/skills/default/terminal-browser/SKILL.md"
pwcmd=/opt/rex/pw-mcp
# The earlier image's entries, exactly as it wrote them, beside settings and servers of the developer's.
write_old() {  # write_old <browser scratch folder>: the settings files as an earlier image left them
  local d="$1" k="$1/keep"
  printf '{"theme":"dark","mcpServers":{"other":{"command":"x"},"playwright":{"type":"stdio","command":"%s","args":[],"env":{}}}}\n' "$pwcmd" >"$d/cl/.claude.json"
  printf '{"model":"m","mcp":{"playwright":{"type":"local","command":["%s"],"enabled":true}}}\n' "$pwcmd" >"$d/home/.config/opencode/opencode.json"
  printf '{"mcpServers":{"playwright":{"command":"%s"},"mine":{"command":"y"}}}\n' "$pwcmd" >"$d/home/.pi/agent/mcp.json"
  printf '{"mcpServers":{"playwright":{"type":"stdio","command":"%s","args":[]}}}\n' "$pwcmd" >"$k/omp/agent/mcp.json"
  printf '{"mcpServers":{"playwright":{"command":"%s","args":[],"env":{}}}}\n' "$pwcmd" >"$d/home/.kiro/settings/mcp.json"
  printf 'model = "m"\n\n[mcp_servers.playwright]\ncommand = "%s"\nargs = []\n\n[mine]\nx = 1\n' "$pwcmd" >"$d/home/.codex/config.toml"
}
write_old "$scratch4"
omp_overlay="$scratch4/home/.config/omp/gateway.yml"; mkdir -p "$(dirname "$omp_overlay")"
printf 'modelRoles:\n  default: gateway/sonnet\nupdate:\n  auto: false\n' >"$omp_overlay"
run_browser() {  # run_browser [script]
  HOME="$scratch4/home" CLAUDE_CONFIG_DIR="$scratch4/cl" KEEP="$keep" TB="$scratch4/tb" PATH="$scratch4/nobin:$PATH" PI_CONFIG_FILES="$omp_overlay" \
    bash "${1:-$DIR/image/rex-browser.sh}" >/dev/null 2>&1 || fail "rex-browser.sh exited non-zero"
}
state4() { (cd "$scratch4" && find home cl keep -type f ! -name '*.lock' -print0 | sort -z | xargs -0 sha256sum); }
chmod 640 "$scratch4/home/.pi/agent/mcp.json"
run_browser; first="$(state4)"; run_browser
[[ "$(state4)" == "$first" ]] || fail "rex-browser.sh changed something on its second run"
entry_is() { jq -e "$2" "$1" >/dev/null 2>&1; } # entry_is <file> <jq test>
# Every earlier entry is gone, the developer's settings and servers beside it are not.
cleaned_ok() {  # cleaned_ok <browser scratch folder>
  local d="$1" k="$1/keep"
  entry_is "$d/cl/.claude.json" '.mcpServers == {other: {command: "x"}} and .theme == "dark"' &&
  entry_is "$d/home/.config/opencode/opencode.json" '.mcp == {} and .model == "m"' &&
  entry_is "$d/home/.pi/agent/mcp.json" '.mcpServers == {mine: {command: "y"}}' && [[ "$(stat -c %a "$d/home/.pi/agent/mcp.json")" == 640 ]] &&
  entry_is "$k/omp/agent/mcp.json" '.mcpServers == {}' && entry_is "$d/home/.kiro/settings/mcp.json" '.mcpServers == {}' &&
  [[ "$(cat "$d/home/.codex/config.toml")" == $'model = "m"\n\n[mine]\nx = 1' ]]
}
cleaned_ok "$scratch4" || fail "rex-browser.sh did not remove the earlier Playwright MCP entries, or removed a setting beside one, or changed a mode"
# The overlay is not touched any more (omp's own browser tool stays on).
[[ "$(cat "$omp_overlay")" == $'modelRoles:\n  default: gateway/sonnet\nupdate:\n  auto: false' ]] || fail "rex-browser.sh changed Oh My Pi's overlay"
# What differs from what the earlier image wrote is the developer's: an edited command, an extra argument, a file
# that is not JSON, and a Codex table with another line all stay.
printf '{"mcpServers":{"playwright":{"type":"stdio","command":"/mine","args":[],"env":{}}}}\n' >"$scratch4/cl/.claude.json"
printf '{"mcpServers":{"playwright":{"command":"%s","args":["--x"],"env":{}}}}\n' "$pwcmd" >"$scratch4/home/.kiro/settings/mcp.json"
printf '{"mcpServers":{"playwright":{"command":"%s","env":{"A":"b"}}}}\n' "$pwcmd" >"$scratch4/home/.pi/agent/mcp.json"
printf 'not json\n' >"$keep/omp/agent/mcp.json"
printf '{"mcp":{"playwright":{"type":"local","command":["%s","--x"],"enabled":true}}}\n' "$pwcmd" >"$scratch4/home/.config/opencode/opencode.json"
printf '[mcp_servers.playwright]\ncommand = "%s"\nargs = ["--x"]\n' "$pwcmd" >"$scratch4/home/.codex/config.toml"
state_own="$(state4)"; run_browser
[[ "$(state4)" == "$state_own" ]] || fail "rex-browser.sh changed a Playwright MCP entry that is not exactly the earlier image's, or a file that is not JSON"
# Codex's config.toml is edited by exact text match, so the cases that match by accident or damage the file are
# checked on their own: a link into S3 Files stays a link with its target cleaned, a file with a NUL byte and a block
# inside a multi-line string are left as they are, and no temporary file is left beside the file.
codex_case_ok() {  # codex_case_ok <rex-browser.sh>
  local blk h="$scratch4/home/.codex" k="$keep/codex" nul
  blk=$'\n[mcp_servers.playwright]\ncommand = "'"$pwcmd"$'"\nargs = []\n'
  mkdir -p "$k"; rm -f "$h/config.toml"
  printf 'model = "m"\n%s\n[mine]\nx = 1\n' "$blk" >"$k/config.toml"; ln -s "$k/config.toml" "$h/config.toml"
  run_browser "$1"
  [[ -L "$h/config.toml" && "$(cat "$k/config.toml")" == $'model = "m"\n\n[mine]\nx = 1' && -z "$(ls -A "$k" | grep -v '^config.toml$')" ]] || return 1
  rm -f "$h/config.toml"; printf 'model = "m"\n%s\n[mine]\nx = 1\n' "$blk" >"$h/config.toml"; printf '\0' >>"$h/config.toml"; nul="$(sha256sum <"$h/config.toml")"
  run_browser "$1"; [[ "$(sha256sum <"$h/config.toml")" == "$nul" ]] || return 1
  local q before
  for q in '"""' "'''"; do
    { echo 'x = 1'; printf 'note = %s\n%s%s\n' "$q" "${blk#$'\n'}" "$q"; } >"$h/config.toml"
    before="$(sha256sum <"$h/config.toml")"; run_browser "$1"; [[ "$(sha256sum <"$h/config.toml")" == "$before" ]] || return 1
  done
  for q in '"""' "'''"; do   # a comment holding the delimiter must not cancel a real opener
    { echo "# $q"; printf 'note = %s\n%s%s\n' "$q" "${blk#$'\n'}" "$q"; } >"$h/config.toml"
    before="$(sha256sum <"$h/config.toml")"; run_browser "$1"; [[ "$(sha256sum <"$h/config.toml")" == "$before" ]] || return 1
  done
}
codex_case_ok "$DIR/image/rex-browser.sh" || fail "rex-browser.sh mishandled Codex's config.toml: a link, a file with a NUL byte, or a block inside a multi-line string"
for e in 's/ && "\$(LC_ALL=C; echo \${#txt})" == "\$(wc -c <"\$codex_cfg")"//' 's/ \&\& "\$before" != \*"'"'''"'"\*//' 's/^    if \[\[ "\$before" != .*; then$/    if true; then/' \
    's/^codex_cfg="\$(readlink -f "\${HOME:?}\/.codex\/config.toml" 2>\/dev\/null)"/codex_cfg="$HOME\/.codex\/config.toml"/'; do
  m="$(mutate "$DIR/image/rex-browser.sh" "$e")" || { fail "rex-browser.sh Codex mutant $e is stale"; continue; }
  ! codex_case_ok "$m" || fail "rex-browser.sh Codex mutant not caught: $e"
done
for s in "$scratch4/cl/skills/terminal-browser" "$scratch4/home/.kiro/skills/terminal-browser" "$scratch4/home/.agents/skills/terminal-browser"; do
  [[ "$(cat "$s/SKILL.md" 2>/dev/null)" == 'tb skill' ]] || fail "the terminal-browser skill is missing in $s"
done
[[ "$(cat "$scratch4/home/.kiro/skills/rex/SKILL.md" 2>/dev/null)" == 'rex skill' ]] || fail "the Rex skill is not in Kiro CLI's skills folder"
# Mutants: each of these edits to rex-browser.sh must fail one of the checks above.
mutant_browser_ok() {  # mutant_browser_ok <script>: true when the script still cleans the earlier entries and keeps the others
  write_old "$scratch4"; chmod 640 "$scratch4/home/.pi/agent/mcp.json"; run_browser "$1"
  cleaned_ok "$scratch4" || return 1
  printf '{"mcpServers":{"playwright":{"type":"stdio","command":"/mine","args":[],"env":{}}}}\n' >"$scratch4/cl/.claude.json"
  printf '{"mcpServers":{"playwright":{"command":"%s","args":["--x"],"env":{}}}}\n' "$pwcmd" >"$scratch4/home/.kiro/settings/mcp.json"
  printf '[mcp_servers.playwright]\ncommand = "%s"\nargs = ["--x"]\n' "$pwcmd" >"$scratch4/home/.codex/config.toml"
  local before; before="$(state4)"; run_browser "$1"; [[ "$(state4)" == "$before" ]]
}
mutant_browser_ok "$DIR/image/rex-browser.sh" || fail "the mutant check does not pass on the real rex-browser.sh"
for e in 's/^  unmerge "\$claude_cfg" .*/  true/' 's/"\${txt\/"\$old"\/}"/"$txt"/' 's/getpath(\$path) == \$want/getpath($path) != null/' \
    's/chmod --reference="\$f" "\$tmp" 2>\/dev\/null/true/' 's/^unmerge "\$HOME\/.kiro\/settings\/mcp.json".*/true/' 's/^unmerge "\$KEEP\/omp\/agent\/mcp.json".*/true/' \
    's/^unmerge "\$HOME\/.pi\/agent\/mcp.json".*/true/' 's/^unmerge "\$HOME\/.config\/opencode\/opencode.json".*/true/'; do
  m="$(mutate "$DIR/image/rex-browser.sh" "$e")" || { fail "rex-browser.sh mutant $e is stale"; continue; }
  ! mutant_browser_ok "$m" || fail "rex-browser.sh mutant not caught: $e"
done
grep -q 'sha256sum -c' "$df" && grep -q '^ARG TB_SHA256_AMD64=[0-9a-f]\{64\}$' "$df" && grep -q '^ARG TB_SHA256_ARM64=[0-9a-f]\{64\}$' "$df" &&
  grep -q 'terminal-browser-linux-\$a.tar.gz' "$df" && grep -q '^ENV TERMINAL_BROWSER_NO_TELEMETRY=1 ELECTRON_DISABLE_SANDBOX=1$' "$df" &&
  grep -q 'TERMINAL_BROWSER_NO_TELEMETRY|ELECTRON_DISABLE_SANDBOX|' "$ep" ||
  fail "the Dockerfile does not install a pinned, checked terminal-browser with telemetry off"
! grep -q 'terminal-browser.sh/install"\|install | *bash' "$df" || fail "the Dockerfile runs terminal-browser's installer script"
# No Playwright MCP server in the image: no package, no launcher.
! grep -qi 'playwright/mcp\|playwright-mcp\|pw-mcp' "$df" && [[ ! -e "$DIR/image/pw-mcp.sh" ]] || fail "the image still installs the Playwright MCP server"
grep -q 'rex-browser.sh /opt/rex/' "$df" && grep -q '^/opt/rex/rex-browser.sh$' "$ep" ||
  fail "the Dockerfile or the entrypoint does not install or run the browser tools' start-up config"

# 9. What the developer sets up or installs persists on S3 Files: the entrypoint links each CLI's skills and settings
# folders, the shell and SSH files and the install prefixes into /workspace/.home, and never overwrites what is there.
# The two helpers are run here on a scratch folder; the links are checked in the entrypoint.
scratch9="$scratch/persist"; mkdir -p "$scratch9/keep/ssh" "$scratch9/home/.config/real" "$scratch9/home/.local/bin"
echo kept >"$scratch9/keep/ssh/known_hosts"; echo mine >"$scratch9/keep/dotfiles-bashrc"; echo 'x' >"$scratch9/home/.config/real/file"
echo skel >"$scratch9/home/.bashrc"; echo old >"$scratch9/home/.local/bin/local-only"
fns="$(sed -n '/^persist() {$/,/^link "\$KEEP\/pi"/p' "$ep" | sed '$d')"
[[ -n "$fns" ]] || fail "the entrypoint has no persist and persist_file helpers"
run_persist() {
  KEEP="$scratch9/keep" HOME="$scratch9/home" bash -c 'log() { echo "$*"; }; '"$fns"'
    persist ssh "$HOME/.ssh" 700; persist config/real "$HOME/.config/real"; persist local/bin "$HOME/.local/bin"
    persist_file dotfiles-bashrc "$HOME/.bashrc"; persist_file dotfiles/bashrc2 "$HOME/.bashrc2"' >/dev/null 2>&1
}
run_persist; run_persist
[[ -L "$scratch9/home/.ssh" && "$(cat "$scratch9/home/.ssh/known_hosts")" == kept ]] || fail "persist does not link ~/.ssh to the kept folder, or changed what is in it"
[[ -d "$scratch9/home/.config/real" && ! -L "$scratch9/home/.config/real" && "$(cat "$scratch9/home/.config/real/file")" == x ]] ||
  fail "persist replaced a folder that has files in it"
[[ ! -L "$scratch9/home/.local/bin" && -e "$scratch9/home/.local/bin/local-only" ]] || fail "persist replaced a non-empty local folder"
[[ -L "$scratch9/home/.bashrc" && "$(cat "$scratch9/home/.bashrc")" == mine ]] || fail "persist_file overwrote the kept file with the pod's copy"
[[ -L "$scratch9/home/.bashrc2" && -e "$scratch9/keep/dotfiles/bashrc2" ]] || fail "persist_file does not make an absent kept file"
for want in 'persist_file codex/config.toml "$HOME/.codex/config.toml"' 'persist_file codex/hooks.json "$HOME/.codex/hooks.json"' \
  "echo '{}' >\"\$KEEP/codex/hooks.json\"" 'for n in skills prompts rules memories; do persist "codex/$n"' \
  'for n in skills agents steering prompts; do persist "kiro/$n"' 'persist kiro/settings "$HOME/.kiro/settings" 700' \
  'persist agents "$HOME/.agents"' 'persist config/opencode "$HOME/.config/opencode"' 'for n in bin lib; do persist "local/$n"' \
  'persist ssh "$HOME/.ssh" 700' '$KEEP/local/$n/.keep' 'persist_file dotfiles/bashrc "$HOME/.bashrc"' 'persist_file dotfiles/profile "$HOME/.profile"' \
  'persist_file dotfiles/bash_history "$HOME/.bash_history"' 'export PATH="$PATH:$HOME/.local/bin"'; do
  grep -qF -- "$want" "$ep" || fail "the entrypoint does not persist: $want"
done
grep -q '^    npm_config_prefix=\$HOME/.local \\$' "$df" && grep -q '^    GOBIN=\$HOME/.local/bin \\$' "$df" && grep -q '^    CARGO_INSTALL_ROOT=\$HOME/.local \\$' "$df" &&
  grep -q 'npm_config_prefix' "$ep" || fail "the install prefixes (npm, go, cargo) do not point at ~/.local, or SSH shells do not get them"
# The generated files are written into the kept ones without replacing the developer's entries.
grep -q "^codex_table tools " "$ep" && grep -q "^codex_table notice.model_migrations " "$ep" && grep -qF "codex_top model " "$ep" &&
  grep -q '^# >>> rex-pod:' "$ep" && grep -qF "'. as \$u | (\$bp * \$u) | .provider = ((\$u.provider // {}) * \$bp.provider)'" "$ep" ||
  fail "the entrypoint does not merge Codex's config.toml and OpenCode's opencode.json"
! grep -qE '^cat >"\$HOME/.codex/config.toml"|^cat >"\$HOME/.config/opencode/opencode.json"' "$ep" || fail "the entrypoint writes Codex's or OpenCode's config over the developer's"
! grep -qF '; : >"$codex_cfg"' "$ep" && ! grep -qF 'echo "{}" >"$oc"' "$ep" || fail "the entrypoint empties Codex's or OpenCode's config"

# 9. Kiro CLI always starts on V3: rex-kiro-engine.sh saves chat.agentEngine = "v3" in ~/.kiro/settings/cli.json at every
# start, whether the file is missing, holds other settings, or holds "v2", keeps the other settings, and leaves a
# file that is not JSON alone; the Dockerfile ships it and the entrypoint runs it.
scratch5="$scratch/kiro-engine"; mkdir -p "$scratch5/a" "$scratch5/b/.kiro/settings" "$scratch5/c/.kiro/settings"
printf '{"chat.agentEngine":"v2","chat.theme":"dark"}' >"$scratch5/b/.kiro/settings/cli.json"
printf 'not json' >"$scratch5/c/.kiro/settings/cli.json"
for h in a b c; do for _ in 1 2; do HOME="$scratch5/$h" bash "$DIR/image/rex-kiro-engine.sh" >/dev/null || true; done; done
[[ "$(jq -c . "$scratch5/a/.kiro/settings/cli.json" 2>/dev/null)" == '{"chat.agentEngine":"v3"}' ]] ||
  fail "rex-kiro-engine.sh does not save chat.agentEngine v3 into a new settings file"
[[ "$(jq -cS . "$scratch5/b/.kiro/settings/cli.json" 2>/dev/null)" == '{"chat.agentEngine":"v3","chat.theme":"dark"}' ]] ||
  fail "rex-kiro-engine.sh does not switch a saved v2 to v3 and keep the other settings"
[[ "$(cat "$scratch5/c/.kiro/settings/cli.json")" == 'not json' ]] || fail "rex-kiro-engine.sh changed a settings file that is not JSON"
grep -q '^COPY --chmod=0755 rex-kiro-engine.sh /opt/rex/$' "$df" && grep -q '^/opt/rex/rex-kiro-engine.sh ' "$ep" ||
  fail "the Dockerfile does not ship rex-kiro-engine.sh or the entrypoint does not run it"


# 11. Resume rules for Kiro CLI and OpenCode (rules in image/init.lua, wrapper image/opencode-resume.sh).
# Kiro CLI reports `kiro-cli chat --agent-engine=v3 --resume-id sess_<uuid>`: the `kiro` rule must name that
# command word for word and take only a sess_ ID, and no rule may name plain `kiro-cli chat` (Rex trusted the report under
# that rule and restarted a new conversation). OpenCode's rule must run /opt/rex/opencode-resume, which waits until
# `opencode session list` shows a session, then runs `opencode --continue`, and falls back to plain `opencode`
# after OPENCODE_RESUME_WAIT seconds. Each check also runs on a copy with one mistake put in, which must fail.
init_ok() {  # init_ok <init.lua>
  local f="$1"
  grep -qF 'rex.set("resume.trust.kiro", {' "$f" &&
    grep -qF 'command = { "kiro-cli", "chat", "--agent-engine=v3", "--resume-id", rex.match.uuid { prefix = "sess_" } },' "$f" &&
    ! grep -qF 'command = { "kiro-cli", "chat" },' "$f" &&
    grep -qF 'run     = { "/opt/rex/opencode-resume" },' "$f"
}
wrapper_ok() {  # wrapper_ok <script>: 0 when it behaves; the stub opencode records how it was run
  local w="$1" d; d="$(mktemp -d "$scratch/ocr.XXXXXX")"; mkdir -p "$d/bin"
  cat >"$d/bin/opencode" <<'STUB'
#!/usr/bin/env bash
if [[ "${1:-}" == session ]]; then
  n=$(( $(cat "$STUB_DIR/n" 2>/dev/null || echo 0) + 1 )); echo "$n" >"$STUB_DIR/n"
  if (( n > ${STUB_EMPTY_CALLS:-0} )); then echo '[{"id":"ses_x"}]'; else echo '[]'; fi
  exit 0
fi
echo "ran: $*" >"$STUB_DIR/ran"
STUB
  chmod +x "$d/bin/opencode"
  PATH="$d/bin:$PATH" STUB_DIR="$d" STUB_EMPTY_CALLS=2 OPENCODE_RESUME_WAIT=20 bash "$w" >/dev/null 2>&1 || return 1
  [[ "$(cat "$d/ran")" == "ran: --continue" && "$(cat "$d/n")" == 3 ]] || return 1   # waited out two empty answers
  rm -f "$d/n" "$d/ran"
  PATH="$d/bin:$PATH" STUB_DIR="$d" STUB_EMPTY_CALLS=999 OPENCODE_RESUME_WAIT=2 bash "$w" >/dev/null 2>&1 || return 1
  [[ "$(cat "$d/ran")" == "ran: " ]] || return 1                                     # no session: plain opencode after the bound
}
init="$DIR/image/init.lua"; wrap="$DIR/image/opencode-resume.sh"
init_ok "$init" || fail "init.lua lacks the kiro rule (sess_ ID, --agent-engine kept) or the OpenCode wrapper run"
wrapper_ok "$wrap" || fail "opencode-resume.sh does not wait for a listed session before --continue, or does not fall back to plain opencode"
for e in 's/prefix = "sess_"/prefix = "x_"/' 's/"--agent-engine=v3", //' 's#/opt/rex/opencode-resume#opencode#' \
    '$a rex.set("resume.trust.kiro-continue", {\n  command = { "kiro-cli", "chat" },\n})'; do
  m="$(mutate "$init" "$e")" || { fail "mutant $e is stale"; continue; }
  ! init_ok "$m" || fail "init.lua mutant not caught: $e"
done
for e in 's/length > 0/length >= 0/' 's/exec opencode --continue/exec opencode/' 's/(( SECONDS < deadline )) ||/true ||/'; do
  m="$(mutate "$wrap" "$e")" || { fail "mutant $e is stale"; continue; }
  ! timeout 15 bash -c "$(declare -f wrapper_ok); scratch='$scratch'; wrapper_ok '$m'" || fail "opencode-resume.sh mutant not caught: $e"
done
grep -q '^COPY --chmod=0755 opencode-resume.sh /opt/rex/opencode-resume$' "$df" || fail "the Dockerfile does not ship opencode-resume.sh as /opt/rex/opencode-resume"
# Kiro CLI's conversations are in the Rex state, which the entrypoint restores at start and saves on SIGTERM,
# not in /tmp, which a restart empties.
grep -qxF 'mkdir -p "$HOME/.kiro"; link "$LIVE/kiro-sessions" "$HOME/.kiro/sessions"' "$ep" && ! grep -q '/tmp/kiro-sessions' "$ep" ||
  fail "the entrypoint does not keep ~/.kiro/sessions in the Rex state (LIVE/kiro-sessions)"

# 12. cargo add, build and install work through the mise shims. mise exports CARGO_HOME for every shim and shell, and
# its value is rust.cargo_home from mise.toml (/opt/rustup-cargo, read-only, used by the build) unless the Dockerfile's
# final ENV sets MISE_CARGO_HOME, which wins. The value `mise env` exports must be a folder the developer can write
# (under /cache), and the entrypoint must link the rustup proxies into it before the `mise env` write, because mise
# looks for rustup there. Each condition also runs on a copy with one mistake put in, which must fail.
cargo_ok() {  # cargo_ok <Dockerfile> <entrypoint> <mise.toml>
  local eff m l
  # the value on the line right after the final ENV's first line, not a comment or a RUN that mentions it
  eff="$(grep -A1 '^ENV MISE_DATA_DIR=/cache/mise-data \\$' "$1" | sed -n 's/^    MISE_CARGO_HOME=\([^ ]*\) \\$/\1/p')"
  [[ -n "$eff" ]] || eff="$(sed -n 's/^rust.cargo_home = "\(.*\)"$/\1/p' "$3")"
  [[ "$eff" == /cache/* ]] || return 1
  grep -q '^    CARGO_HOME=/cache/cargo \\$' "$1" || return 1
  grep -q '^rust.cargo_home = "/opt/rustup-cargo"$' "$3" || return 1
  m="$(grep -n '^mise env -s bash >"\$HOME/.rex-pod-env"$' "$2" | cut -d: -f1)"
  l="$(grep -n '^  for p in /opt/rustup-cargo/bin/\*; do$' "$2" | cut -d: -f1)"
  grep -q '^if \[\[ -x /opt/rustup-cargo/bin/rustup \]\] && mkdir -p "\$CARGO_HOME/bin"; then$' "$2" || return 1
  grep -q 'ln -sfn "\$p" "\$CARGO_HOME/bin/\${p##\*/}"' "$2" || return 1
  [[ -n "$m" && -n "$l" && "$l" -lt "$m" ]] || return 1
  ! grep -q "CARGO_HOME=/opt/rustup-cargo" "$2"
}
cargo_ok "$df" "$ep" "$DIR/image/mise.toml" || fail "CARGO_HOME as mise exports it is not writable (MISE_CARGO_HOME in the Dockerfile's final ENV), or the entrypoint does not link the rustup proxies before the mise env write, or mise.toml lost rust.cargo_home"
for e in 's#MISE_CARGO_HOME=/cache/cargo#MISE_CARGO_HOME=/opt/rustup-cargo#' '/MISE_CARGO_HOME=/d' 's/^    MISE_CARGO_HOME=/    # MISE_CARGO_HOME=/'; do
  m="$(mutate "$df" "$e")" || { fail "mutant $e is stale"; continue; }
  ! cargo_ok "$m" "$ep" "$DIR/image/mise.toml" || fail "cargo mutant not caught in the Dockerfile: $e"
done
for e in '\#ln -sfn "\$p"#d' 's#^if \[\[ -x /opt/rustup-cargo/bin/rustup \]\] \&\& #if #' 's#^  for p in /opt/rustup-cargo/bin/\*; do$#  for p in /opt/rustup-cargo/bin/x*; do#'; do
  m="$(mutate "$ep" "$e")" || { fail "mutant $e is stale"; continue; }
  ! cargo_ok "$df" "$m" "$DIR/image/mise.toml" || fail "cargo mutant not caught in the entrypoint: $e"
done
m="$(mutate "$DIR/image/mise.toml" '/^rust.cargo_home/d')" && { ! cargo_ok "$df" "$ep" "$m" || fail "cargo mutant not caught: rust.cargo_home removed"; }

# 13. Annotations are values: podAnnotations and expose.annotations are merged over the chart's defaults (a key in
# values replaces the default, the other defaults stay), nothing else appears, the schema accepts strings only,
# and expose.sourceRanges stays required with 0.0.0.0/0 refused. Each check runs on a chart copy with one mistake in it.
annot_ok() {  # annot_ok <chart folder>: 0 when the chart behaves
  local c="$1" lv="$1/ci/lint-values.yaml" out
  out="$(helm template dev1 "$c" -f "$lv" 2>&1)" || return 1
  # the lint values add one annotation each; the defaults stay
  [[ "$(grep -c 'example.com/test: pod' <<<"$out")" == 1 && "$(grep -c 'example.com/test: svc' <<<"$out")" == 1 ]] || return 1
  grep -q 'karpenter.sh/do-not-disrupt: "true"' <<<"$out" || return 1
  grep -q 'aws-load-balancer-scheme: internet-facing' <<<"$out" && grep -q 'external-dns.alpha.kubernetes.io/hostname: dev1.example.com' <<<"$out" || return 1
  # a key in values replaces the default, and an empty string counts
  out="$(helm template dev1 "$c" -f "$lv" --set-string 'podAnnotations.karpenter\.sh/do-not-disrupt=false' \
    --set-string 'expose.annotations.service\.beta\.kubernetes\.io/aws-load-balancer-scheme=internal' 2>&1)" || return 1
  grep -q 'karpenter.sh/do-not-disrupt: "false"' <<<"$out" && grep -q 'aws-load-balancer-scheme: internal' <<<"$out" || return 1
  ! grep -q 'scheme: internet-facing' <<<"$out" || return 1
  # an empty string replaces a default too, in both maps
  out="$(helm template dev1 "$c" -f "$lv" --set-string 'podAnnotations.karpenter\.sh/do-not-disrupt=' \
    --set-string 'expose.annotations.service\.beta\.kubernetes\.io/aws-load-balancer-scheme=' 2>&1)" || return 1
  grep -q 'karpenter.sh/do-not-disrupt: ""' <<<"$out" && grep -q 'aws-load-balancer-scheme: ""' <<<"$out" || return 1
  # the schema refuses a value that is not a string, and 0.0.0.0/0
  ! helm template dev1 "$c" -f "$lv" --set podAnnotations.a=1 >/dev/null 2>&1 || return 1
  ! helm template dev1 "$c" -f "$lv" --set expose.annotations.a=true >/dev/null 2>&1 || return 1
  ! helm template dev1 "$c" -f "$lv" --set 'expose.sourceRanges={0.0.0.0/0}' >/dev/null 2>&1 || return 1
  ! helm template dev1 "$c" -f "$lv" --set 'expose.sourceRanges=null' >/dev/null 2>&1 || return 1
}
if command -v helm >/dev/null; then
  annot_ok "$DIR/charts/rex-developer" || fail "the developer chart does not merge podAnnotations and expose.annotations over its defaults, or accepts a bad value"
  chart_copy() {  # chart_copy <file in the chart> <sed expression>: a copy of the chart with one edit; prints its folder
    local d="$scratch/chart.$RANDOM"; cp -r "$DIR/charts/rex-developer" "$d"
    sed -i "$2" "$d/$1"; cmp -s "$DIR/charts/rex-developer/$1" "$d/$1" && { echo "mutant did not change $1" >&2; return 1; }; echo "$d"
  }
  for e in 'templates/sandbox.yaml|s/ .Values.podAnnotations//' 'templates/ssh-nlb.yaml|s/ .Values.expose.annotations//' \
      'templates/_helpers.tpl|s/{{ \$_ := set \$m \$k \$v }}//' \
      'templates/_helpers.tpl|s/{{ \$_ := set \$m \$k \$v }}/{{ if \$v }}{{ \$_ := set \$m \$k \$v }}{{ end }}/' 'templates/_helpers.tpl|s/{{- range \. }}/{{- range (reverse .) }}/' \
      'values.schema.json|/"podAnnotations": {/,/}/s/"type": "string"/"type": ["string","number"]/' \
      'values.schema.json|/"annotations": {/,/}/s/"type": "string"/"type": ["string","boolean"]/' \
      'values.schema.json|s#(\[1-9\]|\[12\]\[0-9\]|3\[0-2\])\$"#([0-9]|[12][0-9]|3[0-2])$"#'; do
    m="$(chart_copy "${e%%|*}" "${e#*|}")" || { fail "annotation mutant $e is stale"; continue; }
    ! annot_ok "$m" || fail "annotation mutant not caught: $e"
  done
fi

# 14. EXTRA_VALUES_FILE goes to Helm before the generated values, so the user's file cannot change what the scripts manage
# (suspended, expose.*, image, keys): Helm lets the later file win. The mutant moves it after.
extra_first_ok() {  # extra_first_ok <common.sh>
  local e g
  e="$(grep -n '^    VALUES_ARGS+=(--values "\$EXTRA_VALUES_FILE")$' "$1" | cut -d: -f1)"
  g="$(grep -n '^  VALUES_ARGS+=(--values "\$VALUES_FILE")$' "$1" | cut -d: -f1)"
  [[ -n "$e" && -n "$g" && "$e" -lt "$g" ]]
}
extra_first_ok "$DIR/scripts/common.sh" || fail "common.sh does not put EXTRA_VALUES_FILE before the generated values file"
m="$(mutate "$DIR/scripts/common.sh" '/^    VALUES_ARGS+=(--values "\$EXTRA_VALUES_FILE")$/d;/^  VALUES_ARGS+=(--values "\$VALUES_FILE")$/a\    VALUES_ARGS+=(--values "$EXTRA_VALUES_FILE")')" &&
  { ! extra_first_ok "$m" || fail "EXTRA_VALUES_FILE order mutant not caught"; }
grep -q 'VALUES_ARGS\[@\]' "$DIR/scripts/start.sh" && grep -q 'hm_upgrade "${VALUES_ARGS\[@\]}"' "$DIR/scripts/common.sh" ||
  fail "start.sh or helm_set does not pass VALUES_ARGS"

# 15. Dependency installs: bun and pnpm are pinned in mise.toml (the bun binary also against a SHA-256 in the
# Dockerfile, which mise itself checks only against GitHub's digest); the caches that would hard-link on S3 Files sit on
# local disk (bun, pnpm store, uv copies); bun -g and uv tool install write under ~/.local, which persists; Maven's
# settings.xml and Gradle's gradle.properties and init.d are kept on S3 Files, and the pod never overwrites what the
# developer put there. Each condition also runs on a copy with one mistake put in, which must fail.
ml="$DIR/image/mise.toml"
deps_ok() {  # deps_ok <Dockerfile> <mise.toml>
  grep -q '^bun = "[0-9][0-9.]*"' "$2" && grep -q '^pnpm = "[0-9][0-9.]*"' "$2" && grep -q '^"npm:yarn" = "1\.22\.[0-9][0-9]*"' "$2" &&
  grep -qF 'bun --version; pnpm --version; yarn --version;' "$1" &&
  grep -q '^    YARN_CACHE_FOLDER=/cache/yarn \\$' "$1" && grep -q '^    YARN_GLOBAL_FOLDER=\$HOME/.local/lib/yarn-global$' "$1" &&
  grep -qF 'pnpm_config_store_dir|BUN_.*|YARN_.*|' "${3:-$ep}" &&
  grep -q '^ARG BUN_SHA256_AMD64=[0-9a-f]\{64\}$' "$1" && grep -q '^ARG BUN_SHA256_ARM64=[0-9a-f]\{64\}$' "$1" &&
  grep -qF 'echo "$s  $(mise which bun)" | sha256sum -c -' "$1" &&
  grep -qF 'amd64) s=$BUN_SHA256_AMD64 ;; arm64) s=$BUN_SHA256_ARM64 ;;' "$1" &&
  grep -q '^    pnpm_config_store_dir=/cache/pnpm-store \\$' "$1" && grep -q '^    BUN_INSTALL_CACHE_DIR=/cache/bun \\$' "$1" &&
  grep -q '^    UV_LINK_MODE=copy \\$' "$1" && grep -q '^    BUN_INSTALL_BIN=\$HOME/.local/bin \\$' "$1" &&
    grep -q '^    BUN_INSTALL_GLOBAL_DIR=\$HOME/.local/lib/bun-global \\$' "$1" && ! grep -q 'UV_TOOL' "$1" &&
  ! grep -q 'COREPACK' "$1" && ! grep -q 'COREPACK' "${3:-$ep}"
}
deps_ok "$df" "$ml" || fail "the image does not pin bun and pnpm (bun's binary checked), or lost a cache or install variable (bun, pnpm store, uv copy, bun -g, uv tool)"
for e in 's/^    YARN_CACHE_FOLDER=.*/    YARN_X=1 \\/' 's/^    YARN_GLOBAL_FOLDER=.*/    YARN_GLOBAL_FOLDER=\/cache\/yarn-global/' 's/; yarn --version;/;/' \
    's/^ARG BUN_SHA256_AMD64=.*/ARG BUN_SHA256_AMD64=0/' 's/^    BUN_INSTALL_CACHE_DIR=.*/    BUN_X=1 \\/' 's/^    pnpm_config_store_dir=.*/    pnpm_config_x=1 \\/' \
    's/^    UV_LINK_MODE=copy/    UV_LINK_MODE=hardlink/' 's/^    BUN_INSTALL_GLOBAL_DIR=.*/    BUN_INSTALL_GLOBAL_DIR=\/cache\/bun-global \\/' \
    's/^    BUN_INSTALL_BIN=.*/    BUN_INSTALL_BIN=\/cache\/bin \\/' 's/^    BUN_INSTALL_BIN=.*/&\n    UV_TOOL_DIR=\/x \\/' 's/^    PLAYWRIGHT_BROWSERS_PATH=/    COREPACK_HOME=\/cache\/corepack \\\n&/' \
    's/\$(mise which bun)" | sha256sum -c -/$(mise which bun)" | cat/'; do
  m="$(mutate "$df" "$e")" || { fail "dependency mutant $e is stale"; continue; }
  ! deps_ok "$m" "$ml" || fail "dependency mutant not caught: $e"
done
for e in '/^bun = /d' '/^pnpm = /d' '/^"npm:yarn" = /d' 's/^"npm:yarn" = "1.22.22"/"npm:yarn" = "latest"/' 's/^pnpm = ".*"/pnpm = "latest"/'; do
  m="$(mutate "$ml" "$e")" || { fail "dependency mutant $e is stale"; continue; }
  ! deps_ok "$df" "$m" || fail "dependency mutant not caught: $e"
done
# Maven and Gradle: run the entrypoint's block on a scratch home, several times, with the developer's own files in place.
mvg="$(sed -n '/^mkdir -p "\$HOME\/.m2"$/,/unmatched rex-pod marker line/p' "$ep" | sed "s#/opt/rex/gradle#$DIR/image/gradle#g"; echo fi)"
mvg_run() {  # mvg_run <block> <keep> <home> <gradle home>
  KEEP="$2" HOME="$3" GRADLE_USER_HOME="$4" bash -c 'log() { echo "$*"; }; '"$fns"'
    '"$1" >/dev/null 2>&1
}
mvg_ok() {  # mvg_ok <block>: 0 when the block behaves; works only inside $scratch
  local b="$1" r="$scratch/mvg.$RANDOM" k h g
  k="$r/keep"; h="$r/home"; g="$r/home/gradle"; mkdir -p "$k" "$h"
  # first start: nothing kept yet
  mvg_run "$b" "$k" "$h" "$g" && mvg_run "$b" "$k" "$h" "$g" || return 1
  [[ -L "$h/.m2/settings.xml" && "$(readlink "$h/.m2/settings.xml")" == "$k/m2/settings.xml" ]] && grep -q '<settings ' "$k/m2/settings.xml" || return 1
  [[ -L "$g/init.d" && -s "$k/gradle/init.d/rex-build-dir.init.gradle.kts" && -L "$g/gradle.properties" ]] || return 1
  [[ "$(grep -c '^org.gradle.projectcachedir=/cache/gradle-project$' "$k/gradle/gradle.properties")" == 1 ]] || return 1
  # the developer edits the kept files; the next starts keep every edit and the pod's property appears once
  rm "$h/.m2/settings.xml" "$g/gradle.properties" "$g/init.d"; rm -r "$h/.m2"
  echo '<settings><mirrors/></settings>' >"$k/m2/settings.xml"; printf 'org.gradle.jvmargs=-Xmx3g\r\nlast=no-newline' >>"$k/gradle/gradle.properties"
  echo '// mine' >"$k/gradle/init.d/mine.init.gradle"
  mvg_run "$b" "$k" "$h" "$g" && mvg_run "$b" "$k" "$h" "$g" || return 1
  [[ "$(cat "$h/.m2/settings.xml")" == '<settings><mirrors/></settings>' && "$(cat "$k/m2/settings.xml")" == '<settings><mirrors/></settings>' ]] || return 1
  grep -qx $'org.gradle.jvmargs=-Xmx3g\r' "$k/gradle/gradle.properties" && grep -qx 'last=no-newline' "$k/gradle/gradle.properties" &&
    [[ "$(grep -c '^org.gradle.projectcachedir=' "$k/gradle/gradle.properties")" == 1 ]] || return 1
  [[ "$(grep -c '^# >>> rex-pod' "$k/gradle/gradle.properties")" == 1 && -e "$g/init.d/mine.init.gradle" && -e "$g/init.d/rex-build-dir.init.gradle.kts" ]] || return 1
  # a developer's own file of the pod's script name, without its marker line, and an unmatched marker line, are left alone
  echo '// my own build dir script' >"$k/gradle/init.d/rex-build-dir.init.gradle.kts"
  printf 'a=1\n# >>> rex-pod: mine\nb=2\nc=3' >"$k/gradle/gradle.properties"; cp "$k/gradle/gradle.properties" "$r/props.before"
  rm "$g/init.d" "$g/gradle.properties"
  mvg_run "$b" "$k" "$h" "$g" && mvg_run "$b" "$k" "$h" "$g" || return 1
  [[ "$(cat "$k/gradle/init.d/rex-build-dir.init.gradle.kts")" == '// my own build dir script' ]] && cmp -s "$k/gradle/gradle.properties" "$r/props.before" || return 1
  printf '# >>> rex-pod: x\nb=2\n# <<< rex-pod <<<\n# >>> rex-pod: y\nc=3\n# <<< rex-pod <<<\n' >"$k/gradle/gradle.properties"; cp "$k/gradle/gradle.properties" "$r/props.before"
  rm "$g/init.d" "$g/gradle.properties"; mvg_run "$b" "$k" "$h" "$g" && cmp -s "$k/gradle/gradle.properties" "$r/props.before" || return 1
  # a dangling link in place of the pod's script is not followed
  rm "$g/init.d" "$g/gradle.properties"; rm -f "$k/gradle/init.d/rex-build-dir.init.gradle.kts"; ln -s "$r/outside" "$k/gradle/init.d/rex-build-dir.init.gradle.kts"
  mvg_run "$b" "$k" "$h" "$g"; [[ ! -e "$r/outside" ]] || return 1; rm -f "$k/gradle/init.d/rex-build-dir.init.gradle.kts"
  # an init.d that is already a real folder with files in it keeps them, and still gets the pod's script
  rm "$g/init.d" "$g/gradle.properties"; mkdir -p "$g/init.d"; echo '// local' >"$g/init.d/local.gradle"; rm -f "$k/gradle/init.d/rex-build-dir.init.gradle.kts"
  mvg_run "$b" "$k" "$h" "$g" || return 1
  [[ -e "$g/init.d/local.gradle" && ! -L "$g/init.d" && -s "$g/init.d/rex-build-dir.init.gradle.kts" ]]
}
[[ -n "$mvg" ]] || fail "the entrypoint has no Maven and Gradle block"
mvg_ok "$mvg" || fail "the Maven and Gradle block does not keep settings.xml, gradle.properties and init.d on S3 Files, or overwrote the developer's files"
m="$(mutate "$ep" 's/pnpm_config_store_dir|BUN_.\*|YARN_.\*|//')" && bash -n "$m" && { ! deps_ok "$df" "$ml" "$m" || fail "SSH environment allowlist mutant not caught"; }
m="$(mutate "$ep" 's/|PLAYWRIGHT_BROWSERS_PATH|/|COREPACK_HOME&/')" && bash -n "$m" && { ! deps_ok "$df" "$ml" "$m" || fail "COREPACK mutant in the entrypoint not caught"; }
head -n1 "$DIR/image/gradle/rex-build-dir.init.gradle.kts" | grep -q '^// rex-pod: ' || fail "the pod's Gradle init script has no marker first line"
for e in 's/^if \[\[ ! -e "\$KEEP\/m2\/settings.xml" \]\]; then/if true; then/' '/persist_file m2\/settings.xml/d' '/^persist gradle\/init.d /d' \
    '/^persist_file gradle\/gradle.properties /d' 's#^  { awk .*#  { cat "$gp"#' 's#\&\& mv "\$gp.new" "\$gp"#\&\& cat "$gp.new" >"$gp.x"#' \
    's#^    cat .*gradle/gradle.properties#    : #' 's#^    echo .\# >>> rex-pod.*#    true#' 's#^\[\[ -f "\$gp" \]\] || : >"\$gp"#cp /dev/null "$gp"#' \
    's#^if \[\[ ! -L "\$gi" \]\] \&\& .*#if true; then#' 's#^if \[\[ "\$gs" == "\$ge" .*#if true; then#' ; do
  m="$(sed "$e" <<<"$mvg")"; [[ "$m" != "$mvg" ]] && bash -n <<<"$m" 2>/dev/null || { fail "Maven/Gradle mutant $e is stale or does not parse"; continue; }
  ! mvg_ok "$m" || fail "Maven/Gradle mutant not caught: $e"
done

# 16. The GitHub CLI: gh is pinned in mise.toml (and checked in the image build), GH_CONFIG_DIR is the folder ~/.config/gh links
# to on S3 Files (so a sign-in is kept across a stop and start, for SSH logins too), that folder is made 0700, and git gets gh's
# credential helper only where the developer's git config has none for the host. Each condition also runs on a copy with one
# mistake put in, which must fail.
gh_ok() {  # gh_ok <Dockerfile> <mise.toml> <entrypoint>
  grep -q '^gh = "[0-9][0-9.]*"' "$2" && grep -qF 'yarn --version; gh --version;' "$1" &&
  grep -q '^    GH_CONFIG_DIR=/workspace/.home/config/gh \\$' "$1" && grep -qF '|GIT_CONFIG_GLOBAL|GH_CONFIG_DIR|' "$3" &&
  grep -qF 'mkdir -p -m 700 "$KEEP/config/gh" && chmod 700 "$KEEP/config/gh"' "$3" && grep -qF 'for n in gh git uv pip; do persist "config/$n"' "$3"
}
gh_ok "$df" "$ml" "$ep" || fail "the image does not pin gh, or GH_CONFIG_DIR is not the kept ~/.config/gh folder (0700, passed to SSH shells)"
for e in 's/^    GH_CONFIG_DIR=.*/    GH_X=1 \\/' 's#^    GH_CONFIG_DIR=.*#    GH_CONFIG_DIR=/home/rex/.config/gh \\#' 's/ gh --version;//'; do
  m="$(mutate "$df" "$e")" || { fail "gh mutant $e is stale"; continue; }
  ! gh_ok "$m" "$ml" "$ep" || fail "gh mutant not caught: $e"
done
m="$(mutate "$ml" '/^gh = /d')" && { ! gh_ok "$df" "$m" "$ep" || fail "gh mutant not caught: gh removed from mise.toml"; }
m="$(mutate "$ml" 's/^gh = .*/gh = "latest"/')" && { ! gh_ok "$df" "$m" "$ep" || fail "gh mutant not caught: gh not pinned"; }
for e in 's/|GH_CONFIG_DIR|/|/' 's/for n in gh git uv pip/for n in git uv pip/'; do
  m="$(mutate "$ep" "$e")" || { fail "gh mutant $e is stale"; continue; }
  ! gh_ok "$df" "$ml" "$m" || fail "gh mutant not caught: $e"
done
# The helper block, run on scratch git configs. Fresh config: each host gets the helper once however often the pod starts, with no
# empty reset entry, next to what the developer has. A helper already set for a host, in the developer's config or at system
# level, is left alone and nothing is added beside it.
ghblk="$(sed -n '/^for h in https:\/\/github.com/,/^done$/p' "$ep")"
gh_helper_ok() {  # gh_helper_ok <block>
  local b="$1" r="$scratch/gh.$RANDOM" h=credential.https://github.com.helper g=credential.https://gist.github.com.helper; mkdir -p "$r"
  local run='log() { echo "$*"; }; '"$b"
  : >"$r/none"; printf '[user]\n\tname = Dev\n' >"$r/gc"
  GIT_CONFIG_SYSTEM="$r/none" GIT_CONFIG_GLOBAL="$r/gc" bash -c "$run" >/dev/null 2>&1 && GIT_CONFIG_SYSTEM="$r/none" GIT_CONFIG_GLOBAL="$r/gc" bash -c "$run" >/dev/null 2>&1 || return 1
  [[ "$(git config -f "$r/gc" --get-all $h)" == '!gh auth git-credential' && "$(git config -f "$r/gc" --get-all $g)" == '!gh auth git-credential' ]] || return 1
  [[ "$(git config -f "$r/gc" user.name)" == Dev ]] || return 1
  # a helper at system level for one host, the developer's own in their git config for the other
  printf '[credential "https://github.com"]\n\thelper = sys\n' >"$r/sys"; printf '[credential "https://gist.github.com"]\n\thelper = store\n' >"$r/gc2"
  GIT_CONFIG_SYSTEM="$r/sys" GIT_CONFIG_GLOBAL="$r/gc2" bash -c "$run" >/dev/null 2>&1 || return 1
  [[ "$(git config -f "$r/gc2" --get-all $h | wc -l)" == 0 && "$(git config -f "$r/gc2" --get-all $g)" == store ]]
}
[[ -n "$ghblk" ]] || fail "the entrypoint has no gh credential helper block"
gh_helper_ok "$ghblk" || fail "the gh credential helper block is not added once, added an empty reset entry, or changed a helper the developer or the system set"
for e in 's#^  git config --get-all .* ||$#  false ||#' 's#git config --get-all#git config --global --get-all#' 's#!gh auth git-credential#!gh auth status#' \
    "s#--add \"credential.\$h.helper\" '!gh#--add \"credential.\$h.helper\" '' \\&\\& git config --global --add \"credential.\$h.helper\" '!gh#"; do
  m="$(sed "$e" <<<"$ghblk")"; [[ "$m" != "$ghblk" ]] && bash -n <<<"$m" 2>/dev/null || { fail "gh helper mutant $e is stale or does not parse"; continue; }
  ! gh_helper_ok "$m" || fail "gh helper mutant not caught: $e"
done
# The folder's mode: the block that makes it, run on a scratch folder that starts 0755 (as on dev1) and, with the chmod mutated away, must not end 0700.
modblk="$(grep -F 'mkdir -p -m 700 "$KEEP/config/gh"' "$ep")"
mod_ok() {  # mod_ok <line>
  local r="$scratch/mod.$RANDOM"; mkdir -p "$r/config/gh"; chmod 755 "$r/config/gh"
  KEEP="$r" bash -c 'log() { echo "$*"; }; '"$1" >/dev/null 2>&1; [[ "$(stat -c %a "$r/config/gh")" == 700 ]]
}
[[ -n "$modblk" ]] && mod_ok "$modblk" || fail "the entrypoint does not make the gh folder mode 700, also when it already exists"
m="$(sed 's# \&\& chmod 700 "\$KEEP/config/gh"##' <<<"$modblk")"; [[ "$m" != "$modblk" ]] && { ! mod_ok "$m" || fail "gh folder mode mutant not caught: chmod removed"; }

# 17. pipx: pinned to a release and its pipx.pyz checked against a SHA-256 in the image build (no installer script), PIPX_HOME is a
# folder under /workspace/.home (the venvs persist) and PIPX_BIN_DIR is ~/.local/bin (kept with npm -g), both passed to SSH shells.
# The two folders pipx fills with caches and logs when PIPX_HOME is set are links to /cache, made once and never over a folder that
# is there. Each condition also runs on a copy with one mistake put in, which must fail.
pipx_ok() {  # pipx_ok <Dockerfile> <entrypoint>
  # The download, the check and the version test are one RUN, in this order, and nothing else writes the pipx file.
  local blk; blk="$(sed -n '/^RUN curl -fsSL -o \/usr\/local\/bin\/pipx /,/^$/p' "$1")"
  [[ "$blk" == *'releases/download/${PIPX_VERSION}/pipx.pyz"; \
    echo "$PIPX_SHA256  /usr/local/bin/pipx" | sha256sum -c -; chmod 0755 /usr/local/bin/pipx; \
    pipx --version | grep -qx "$PIPX_VERSION"'* ]] && [[ "$(grep -c '/usr/local/bin/pipx' "$1")" == 2 ]] &&
  grep -q '^ARG PIPX_VERSION=[0-9][0-9.]*$' "$1" && grep -q '^ARG PIPX_SHA256=[0-9a-f]\{64\}$' "$1" &&
  grep -q '^    PIPX_HOME=/workspace/.home/pipx \\$' "$1" && grep -q '^    PIPX_BIN_DIR=\$HOME/.local/bin \\$' "$1" &&
  grep -qF '|GH_CONFIG_DIR|PIPX_HOME|PIPX_BIN_DIR)$' "$2" && grep -qF 'for n in bin lib; do persist "local/$n"' "$2"
}
pipx_ok "$df" "$ep" || fail "the image does not install a pinned, checked pipx, or PIPX_HOME and PIPX_BIN_DIR are not the kept folders passed to SSH shells"
! grep -qE 'pip3? install .*pipx|install-pipx|pipx\.pypa\.io/.*install' "$df" || fail "the Dockerfile installs pipx some other way than the checked pipx.pyz"
for e in '/^ARG PIPX_SHA256=/d' 's/sha256sum -c -; chmod 0755 \/usr\/local\/bin\/pipx/true; chmod 0755 \/usr\/local\/bin\/pipx/' \
    's/^ARG PIPX_VERSION=.*/ARG PIPX_VERSION=latest/' '/^    pipx --version | grep/a RUN curl -fsSL -o /usr/local/bin/pipx https://example.invalid/pipx.pyz' \
    's#^    echo "\$PIPX_SHA256 .*#    true; chmod 0755 /usr/local/bin/pipx; \\#' \
    's#^    pipx --version | grep -qx "\$PIPX_VERSION"#    pipx --version | grep -qx "$PIPX_VERSION"; cp /dev/null /usr/local/bin/pipx#' 's/^    PIPX_HOME=.*/    PIPX_X=1 \\/' 's#^    PIPX_HOME=.*#    PIPX_HOME=/home/rex/.local/pipx \\#' \
    's/^    PIPX_BIN_DIR=.*/    PIPX_X=2 \\/' 's/^    PIPX_BIN_DIR=.*/    PIPX_BIN_DIR=\/cache\/bin \\/' '/pipx --version | grep/d'; do
  m="$(mutate "$df" "$e")" || { fail "pipx mutant $e is stale"; continue; }
  ! pipx_ok "$m" "$ep" || fail "pipx mutant not caught: $e"
done
for e in 's/|PIPX_HOME|PIPX_BIN_DIR)\$/)$/' 's/|PIPX_BIN_DIR)\$/)$/' 's/for n in bin lib; do persist "local\/\$n"/for n in lib; do persist "local\/$n"/'; do
  m="$(mutate "$ep" "$e")" || { fail "pipx mutant $e is stale"; continue; }
  ! pipx_ok "$df" "$m" || fail "pipx mutant not caught: $e"
done
# The block that makes the folders and the links, run twice on a scratch volume: the links point at the scratch /cache, nothing is
# overwritten when it runs again, and a logs folder the developer's pipx already made on the volume stays a folder with its files.
pxblk="$(sed -n '/^mkdir -p "\$KEEP\/pipx"$/,/^fi$/p' "$ep")"
pipx_links_ok() {  # pipx_links_ok <block>
  local r="$scratch/px.$RANDOM" b; mkdir -p "$r/keep/pipx/logs"; echo old >"$r/keep/pipx/logs/log1"
  b="${1//\/cache\/pipx/$r/cache/pipx}"
  KEEP="$r/keep" bash -c "$b" >/dev/null 2>&1 && KEEP="$r/keep" bash -c "$b" >/dev/null 2>&1 || return 1
  [[ -d "$r/keep/pipx/logs" && ! -L "$r/keep/pipx/logs" && "$(cat "$r/keep/pipx/logs/log1")" == old ]] || return 1
  [[ "$(readlink "$r/keep/pipx/.cache")" == "$r/cache/pipx/cache" && -d "$r/cache/pipx/cache" && -d "$r/cache/pipx/logs" ]] || return 1
  # /cache/pipx cannot be made (a file is in the way): no link is made, the block still ends 0 and says so
  local n="$scratch/px.$RANDOM" out; mkdir -p "$n/keep" && : >"$n/blocked"
  out="$(KEEP="$n/keep" bash -c 'log() { echo "$*"; }; '"${1//\/cache\/pipx/$n/blocked/pipx}" 2>&1)" || return 1
  [[ ! -e "$n/keep/pipx/logs" && ! -L "$n/keep/pipx/.cache" && "$out" == *"could not make"* ]]
}
[[ -n "$pxblk" ]] && pipx_links_ok "$pxblk" || fail "the entrypoint does not link pipx's cache to /cache, or replaced a logs folder that was there"
for e in 's#ln -s /cache/pipx/cache "\$KEEP/pipx/.cache"#true#' 's#^if mkdir -p /cache/pipx/logs /cache/pipx/cache; then#if true; then mkdir -p /cache/pipx/logs /cache/pipx/cache;#' 's#"\$KEEP/pipx/.cache"#"$KEEP/pipx/cache"#g' \
    's#\[\[ -e "\$KEEP/pipx/logs" || -L "\$KEEP/pipx/logs" \]\] ||#rm -rf "$KEEP/pipx/logs";#' 's#/cache/pipx/cache#"$KEEP/pipx/cache"#'; do
  m="$(sed "$e" <<<"$pxblk")"; [[ "$m" != "$pxblk" ]] && bash -n <<<"$m" 2>/dev/null || { fail "pipx links mutant $e is stale or does not parse"; continue; }
  ! pipx_links_ok "$m" || fail "pipx links mutant not caught: $e"
done

# 18. Playwright skills for all six CLIs. The image pins @playwright/cli and checks its npm integrity, takes the playwright-cli and
# playwright-trace skills from the packages, and installs the launcher /usr/local/bin/playwright-cli. rex-browser.sh puts the two
# skills into the folders the CLIs read (Claude Code's, Kiro CLI's and the shared ~/.agents/skills) at every start: a folder the image
# put there is marked with the skill version, is not copied again at the same version, and is refreshed at a new one; a folder with
# no mark is the developer's own and is never touched. Each condition also runs on a copy with one mistake put in, which must fail.
pwcli_ok() {  # pwcli_ok <Dockerfile>
  grep -q '^ARG PLAYWRIGHT_CLI_VERSION=[0-9][0-9.]*$' "$1" && grep -q '^ARG PLAYWRIGHT_CLI_INTEGRITY=sha512-[A-Za-z0-9+/]\{86\}==$' "$1" &&
  grep -qF 'npm install --prefix /opt/playwright-cli --no-audit --no-fund "@playwright/cli@${PLAYWRIGHT_CLI_VERSION}"' "$1" &&
  grep -qF "jq -r '.packages[\"node_modules/@playwright/cli\"].integrity' /opt/playwright-cli/node_modules/.package-lock.json" "$1" &&
  grep -qF '= "$PLAYWRIGHT_CLI_INTEGRITY"' "$1" && grep -qF 'node_modules/playwright-core/package.json' "$1" &&
  grep -qF 'cp -r /opt/playwright-cli/node_modules/@playwright/cli/skills/playwright-cli /opt/rex/skills/' "$1" &&
  grep -qF 'cp -r /opt/playwright-cli/node_modules/playwright-core/lib/tools/skills/playwright-trace /opt/rex/skills/' "$1" &&
  grep -qF 'echo "${PLAYWRIGHT_CLI_VERSION}" >/opt/rex/skills/VERSION' "$1" &&
  grep -q '^COPY --chmod=0755 playwright-cli.sh /usr/local/bin/playwright-cli$' "$1"
}
pwcli_ok "$df" || fail "the image does not pin @playwright/cli with its integrity checked, or does not install its skills and launcher"
for e in 's/^ARG PLAYWRIGHT_CLI_VERSION=.*/ARG PLAYWRIGHT_CLI_VERSION=latest/' '/^ARG PLAYWRIGHT_CLI_INTEGRITY=/d' 's/= "\$PLAYWRIGHT_CLI_INTEGRITY"/= "x"/' \
    's#node_modules/playwright-core/package.json#node_modules/x/package.json#g' '/^COPY --chmod=0755 playwright-cli.sh /d' \
    's#cp -r /opt/playwright-cli/node_modules/playwright-core/lib/tools/skills/playwright-trace /opt/rex/skills/#true#' \
    's#>/opt/rex/skills/VERSION#>/opt/rex/skills/V#' 's#\.packages\["node_modules/@playwright/cli"\]#.packages["node_modules/playwright-core"]#'; do
  m="$(mutate "$df" "$e")" || { fail "playwright-cli mutant $e is stale"; continue; }
  ! pwcli_ok "$m" || fail "playwright-cli mutant not caught: $e"
done
# The launcher, run with a stub node and a stub headless shell: it passes the shell, the browser and headless mode, a value the caller
# set wins, and it stops with a message when the image has no shell.
launcher_ok() {  # launcher_ok <script>
  local r="$scratch/pwl.$RANDOM" s; mkdir -p "$r/b/chromium_headless_shell-1/chrome-headless-shell-linux64" "$r/bin"
  s="$r/b/chromium_headless_shell-1/chrome-headless-shell-linux64/chrome-headless-shell"; printf '#!/bin/sh\n' >"$s"; chmod +x "$s"
  printf '#!/bin/sh\necho "$PLAYWRIGHT_MCP_BROWSER|$PLAYWRIGHT_MCP_EXECUTABLE_PATH|$PLAYWRIGHT_MCP_HEADLESS|$*"\n' >"$r/bin/node"; chmod +x "$r/bin/node"
  [[ "$(PATH="$r/bin:$PATH" PLAYWRIGHT_BROWSERS_PATH="$r/b" sh "$1" open x 2>/dev/null)" == "chromium|$s|1|/opt/playwright-cli/node_modules/@playwright/cli/playwright-cli.js open x" ]] || return 1
  [[ "$(PATH="$r/bin:$PATH" PLAYWRIGHT_BROWSERS_PATH="$r/b" PLAYWRIGHT_MCP_HEADLESS=0 PLAYWRIGHT_MCP_BROWSER=firefox sh "$1" 2>/dev/null | cut -d'|' -f1,3)" == "firefox|0" ]] || return 1
  # node for a caller with a bare PATH: the stub node above is first on PATH, so the fallback is checked as written
  grep -qxF 'PATH="$PATH:/opt/mise/shims"   # node, for a caller with a bare PATH' "$1" || return 1
  ! PATH="$r/bin:$PATH" PLAYWRIGHT_BROWSERS_PATH="$r/none" sh "$1" >/dev/null 2>"$r/err" && grep -q 'no Chromium headless shell' "$r/err"
}
pl="$DIR/image/playwright-cli.sh"
launcher_ok "$pl" || fail "playwright-cli.sh does not pass the headless shell, the browser and headless mode, let a caller's value win, or stop when the shell is missing"
for e in 's/PLAYWRIGHT_MCP_HEADLESS="\${PLAYWRIGHT_MCP_HEADLESS:-1}"/PLAYWRIGHT_MCP_HEADLESS=1/' 's/PLAYWRIGHT_MCP_BROWSER:-chromium/PLAYWRIGHT_MCP_BROWSER:-chrome/' \
    's/PLAYWRIGHT_MCP_EXECUTABLE_PATH:-\$shell/PLAYWRIGHT_MCP_EXECUTABLE_PATH:-\/x/' 's/^\[ -x "\$shell" \] || //' 's#/opt/playwright-cli/node_modules/@playwright/cli/playwright-cli.js#/opt/playwright-mcp/cli.js#' 's#PATH="\$PATH:/opt/mise/shims"#PATH="$PATH:/definitely-missing"#'; do
  m="$(mutate "$pl" "$e")" || { fail "playwright-cli.sh mutant $e is stale"; continue; }
  ! launcher_ok "$m" || fail "playwright-cli.sh mutant not caught: $e"
done
# rex-browser.sh on a scratch HOME with a stub image skills folder.
skills_ok() {  # skills_ok <rex-browser.sh>
  local r="$scratch/sk.$RANDOM" d f s; mkdir -p "$r/sk/playwright-cli" "$r/sk/playwright-trace" "$r/cl" "$r/home/.agents/skills/playwright-trace" "$r/keep" "$r/nobin"
  echo "cli skill" >"$r/sk/playwright-cli/SKILL.md"; echo "trace skill" >"$r/sk/playwright-trace/SKILL.md"; echo v1 >"$r/sk/VERSION"
  echo "mine" >"$r/home/.agents/skills/playwright-trace/SKILL.md"                      # the developer's own skill of the same name
  printf '#!/bin/sh\nexit 0\n' >"$r/nobin/terminal-browser"; chmod +x "$r/nobin/terminal-browser"
  local run='HOME="$r/home" CLAUDE_CONFIG_DIR="$r/cl" KEEP="$r/keep" TB="$r/none" SK="$r/sk" PATH="$r/nobin:$PATH" bash "$1" >/dev/null 2>&1'
  r="$r" bash -c "$run" _ "$1" || return 1
  for d in "$r/cl/skills" "$r/home/.kiro/skills" "$r/home/.agents/skills"; do
    [[ "$(cat "$d/playwright-cli/SKILL.md" 2>/dev/null)" == 'cli skill' && "$(cut -d" " -f1 "$d/playwright-cli/.rex-image-skill" 2>/dev/null)" == v1 ]] || return 1
  done
  for d in "$r/cl/skills" "$r/home/.kiro/skills"; do [[ "$(cat "$d/playwright-trace/SKILL.md" 2>/dev/null)" == 'trace skill' ]] || return 1; done
  [[ "$(cat "$r/home/.agents/skills/playwright-trace/SKILL.md")" == mine && ! -e "$r/home/.agents/skills/playwright-trace/.rex-image-skill" ]] || return 1
  # a second start at the same version copies nothing again: the folder is the same one (same inode)
  local ino; ino="$(stat -c %i "$r/cl/skills/playwright-cli")"
  r="$r" bash -c "$run" _ "$1" || return 1
  [[ "$(stat -c %i "$r/cl/skills/playwright-cli")" == "$ino" ]] || return 1
  # a new version refreshes it, and the developer's own folder is still theirs; a folder the developer edited after the image
  # installed it (the marker stays) is left as it is too
  echo edited >"$r/home/.kiro/skills/playwright-cli/SKILL.md"
  mkdir "$r/home/.agents/skills/playwright-cli/mine-empty"                       # an added empty folder counts as an edit too
  echo "cli skill 2" >"$r/sk/playwright-cli/SKILL.md"; echo v2 >"$r/sk/VERSION"
  r="$r" bash -c "$run" _ "$1" || return 1
  [[ "$(cat "$r/home/.kiro/skills/playwright-cli/SKILL.md")" == edited && -d "$r/home/.agents/skills/playwright-cli/mine-empty" ]] || return 1
  [[ "$(cat "$r/cl/skills/playwright-cli/SKILL.md")" == 'cli skill 2' && "$(cut -d" " -f1 "$r/cl/skills/playwright-cli/.rex-image-skill" 2>/dev/null)" == v2 ]] || return 1
  [[ "$(cat "$r/home/.agents/skills/playwright-trace/SKILL.md")" == mine ]] || return 1
  # a copy that fails leaves the folder that was there, and no half-copied one
  mkdir -p "$r/failcp"; printf '#!/bin/sh\nexit 1\n' >"$r/failcp/cp"; chmod +x "$r/failcp/cp"; echo v3 >"$r/sk/VERSION"
  r="$r" bash -c "PATH=$r/failcp:\$PATH; $run" _ "$1" || return 1
  [[ "$(cat "$r/cl/skills/playwright-cli/SKILL.md")" == 'cli skill 2' && ! -e "$r/cl/skills/.playwright-cli.rex-new" ]] || return 1
  # a rename that fails puts the old folder back
  mkdir -p "$r/failmv"; printf '#!/bin/sh\ncase "$*" in *.rex-new*) exit 1 ;; esac\nexec /bin/mv "$@"\n' >"$r/failmv/mv"; chmod +x "$r/failmv/mv"
  r="$r" bash -c "PATH=$r/failmv:\$PATH; $run" _ "$1" || return 1
  [[ "$(cat "$r/cl/skills/playwright-cli/SKILL.md")" == 'cli skill 2' && -z "$(ls -A "$r"/cl/skills | grep '^\.playwright-cli')" ]] || return 1
  # no skills in the image (an older image): nothing is made and the start still succeeds
  rm -r "$r/sk"; r="$r" bash -c "$run" _ "$1"
}
skills_ok "$DIR/image/rex-browser.sh" || fail "rex-browser.sh does not install the Playwright skills for the six CLIs, copies them again at the same version, or changes a developer's own skill"
for e in 's/\[\[ "\${mark%% \*}" == "\$ver" \]\] \&\& return 0/true/' \
    's/\[\[ "\${mark#\* }" == "\$(skill_hash "\$to")" \]\] || {.*return 0; }/true/' 's#"\$HOME/.kiro/skills" "\$HOME/.agents/skills"; do#"$HOME/.agents/skills"; do#' 's#for d in "\$CLAUDE_CONFIG_DIR/skills" #for d in #' 's/for s in playwright-cli playwright-trace; do/for s in playwright-cli; do/' \
    's# \&\& echo "\$ver \$(skill_hash "\$tmp")" >"\$tmp/.rex-image-skill"##' 's#\[\[ -e "\$bak" \]\] \&\& mv "\$bak" "\$to"; ##' \
    's#^  (cd "\$1" \&\& { find \. -mindepth 1.*sort$#  (cd "$1" \&\& { true#'; do
  m="$(mutate "$DIR/image/rex-browser.sh" "$e")" || { fail "skills mutant $e is stale"; continue; }
  ! skills_ok "$m" || fail "skills mutant not caught: $e"
done

# 19. agent-browser for all six CLIs. The image pins agent-browser and its platform package (the native binary), checks both npm
# integrities, runs no install script (its postinstall can download a binary), and takes the agent-browser skill from the package.
# The launcher /usr/local/bin/agent-browser gives it the image's headless shell, the package's skill guides and no update check, a
# caller's value winning. rex-browser.sh installs the skill like the Playwright skills (section 18), from its own folder and version.
ab_ok() {  # ab_ok <Dockerfile>
  grep -q '^ARG AGENT_BROWSER_VERSION=[0-9][0-9.]*$' "$1" &&
  for a in '' _AMD64 _ARM64; do grep -q "^ARG AGENT_BROWSER_INTEGRITY$a=sha512-[A-Za-z0-9+/]\{86\}==\$" "$1" || return 1; done &&
  grep -qF 'amd64) a=x64 s=$AGENT_BROWSER_INTEGRITY_AMD64 ;; arm64) a=arm64 s=$AGENT_BROWSER_INTEGRITY_ARM64 ;;' "$1" &&
  grep -qF 'npm install --prefix /opt/agent-browser --ignore-scripts --no-audit --no-fund "agent-browser@${AGENT_BROWSER_VERSION}"' "$1" &&
  grep -qF "test \"\$(jq -r '.packages[\"node_modules/agent-browser\"].integrity' \"\$l\")\" = \"\$AGENT_BROWSER_INTEGRITY\"" "$1" &&
  grep -qF 'test "$(jq -r --arg p "node_modules/@agent-browser/cli-linux-$a-gnu" '"'"'.packages[$p].integrity'"'"' "$l")" = "$s"' "$1" &&
  grep -qF 'ln -s "../node_modules/@agent-browser/cli-linux-$a-gnu/bin/agent-browser" /opt/agent-browser/bin/agent-browser' "$1" &&
  grep -qF 'cp -r /opt/agent-browser/node_modules/agent-browser/skills/agent-browser /opt/rex/agent-browser-skills/' "$1" &&
  grep -qF 'echo "${AGENT_BROWSER_VERSION}" >/opt/rex/agent-browser-skills/VERSION' "$1" &&
  grep -qF 'test "$(/opt/agent-browser/bin/agent-browser --version)" = "agent-browser ${AGENT_BROWSER_VERSION}"' "$1" &&
  grep -q '^COPY --chmod=0755 agent-browser.sh /usr/local/bin/agent-browser$' "$1"
}
ab_ok "$df" || fail "the image does not pin agent-browser and its native binary with both integrities checked and no install script, or does not install its skill and launcher"
for e in 's/^ARG AGENT_BROWSER_VERSION=.*/ARG AGENT_BROWSER_VERSION=latest/' '/^ARG AGENT_BROWSER_INTEGRITY_ARM64=/d' 's/ --ignore-scripts / /' \
    's/= "\$AGENT_BROWSER_INTEGRITY"/= "x"/' 's/'"'"'\.packages\[\$p\]\.integrity'"'"' "\$l")" = "\$s"/'"'"'.packages[$p].integrity'"'"' "$l")" = "$a"/' \
    's/a=x64 s=\$AGENT_BROWSER_INTEGRITY_AMD64/a=x64 s=$AGENT_BROWSER_INTEGRITY_ARM64/' '/^COPY --chmod=0755 agent-browser.sh /d' \
    's#>/opt/rex/agent-browser-skills/VERSION#>/opt/rex/agent-browser-skills/V#' 's#cli-linux-\$a-gnu/bin/agent-browser" /opt#cli-linux-$a-musl/bin/agent-browser" /opt#' \
    '/^ARG AGENT_BROWSER_INTEGRITY=/d' '/^ARG AGENT_BROWSER_INTEGRITY_AMD64=/d' 's#cp -r /opt/agent-browser/node_modules/agent-browser/skills/agent-browser /opt/rex/agent-browser-skills/#true#' \
    's#test "\$(/opt/agent-browser/bin/agent-browser --version)" = #true "x" = #'; do
  m="$(mutate "$df" "$e")" || { fail "agent-browser mutant $e is stale"; continue; }
  ! ab_ok "$m" || fail "agent-browser mutant not caught: $e"
done
# The launcher with a stub binary (its fixed path is replaced on a copy) and a stub headless shell.
ab_launcher_ok() {  # ab_launcher_ok <script>
  local r="$scratch/abl.$RANDOM" s c; mkdir -p "$r/b/chromium_headless_shell-1/chrome-headless-shell-linux64" "$r/bin"
  s="$r/b/chromium_headless_shell-1/chrome-headless-shell-linux64/chrome-headless-shell"; printf '#!/bin/sh\n' >"$s"; chmod +x "$s"
  printf '#!/bin/sh\necho "$AGENT_BROWSER_EXECUTABLE_PATH|$AGENT_BROWSER_SKILLS_DIR|$AGENT_BROWSER_NO_VERSION_CHECK|$AGENT_BROWSER_ARGS|$*"\n' >"$r/bin/ab"; chmod +x "$r/bin/ab"
  grep -qxF 'exec /opt/agent-browser/bin/agent-browser "$@"' "$1" || return 1
  c="$r/launcher"; sed "s#^exec /opt/agent-browser/bin/agent-browser #exec $r/bin/ab #" "$1" >"$c"
  [[ "$(env -u AGENT_BROWSER_EXECUTABLE_PATH -u AGENT_BROWSER_SKILLS_DIR -u AGENT_BROWSER_NO_VERSION_CHECK -u AGENT_BROWSER_ARGS PLAYWRIGHT_BROWSERS_PATH="$r/b" sh "$c" open x 2>/dev/null)" == \
     "$s|/opt/agent-browser/node_modules/agent-browser/skill-data|1|--no-sandbox|open x" ]] || return 1
  [[ "$(PLAYWRIGHT_BROWSERS_PATH="$r/b" AGENT_BROWSER_EXECUTABLE_PATH=/mine AGENT_BROWSER_SKILLS_DIR=/sk AGENT_BROWSER_NO_VERSION_CHECK=0 AGENT_BROWSER_ARGS=--x sh "$c" 2>/dev/null)" == "/mine|/sk|0|--x,--no-sandbox|" ]] || return 1
  # the caller's own arguments keep --no-sandbox once, and a newline-separated list gets it on a line of its own
  [[ "$(PLAYWRIGHT_BROWSERS_PATH="$r/b" AGENT_BROWSER_ARGS=--a,--no-sandbox sh "$c" 2>/dev/null | cut -d'|' -f4)" == --a,--no-sandbox ]] || return 1
  # padding around a comma-separated argument is ignored; an empty value gets the flag; x--no-sandbox is another flag
  [[ "$(PLAYWRIGHT_BROWSERS_PATH="$r/b" AGENT_BROWSER_ARGS='--a, --no-sandbox ' sh "$c" 2>/dev/null | cut -d'|' -f4)" == '--a, --no-sandbox ' ]] || return 1
  [[ "$(PLAYWRIGHT_BROWSERS_PATH="$r/b" AGENT_BROWSER_ARGS= sh "$c" 2>/dev/null | cut -d'|' -f4)" == --no-sandbox ]] || return 1
  [[ "$(PLAYWRIGHT_BROWSERS_PATH="$r/b" AGENT_BROWSER_ARGS=x--no-sandbox sh "$c" 2>/dev/null | cut -d'|' -f4)" == x--no-sandbox,--no-sandbox ]] || return 1
  # only the whole argument counts: --no-sandbox-foo is another flag
  [[ "$(PLAYWRIGHT_BROWSERS_PATH="$r/b" AGENT_BROWSER_ARGS=--no-sandbox-foo sh "$c" 2>/dev/null | cut -d'|' -f4)" == --no-sandbox-foo,--no-sandbox ]] || return 1
  local o; o="$(PLAYWRIGHT_BROWSERS_PATH="$r/b" AGENT_BROWSER_ARGS=$'--a=1,2\n--b' sh "$c" 2>/dev/null)"; o="${o#*|*|*|}"
  [[ "${o%|*}" == $'--a=1,2\n--b\n--no-sandbox' ]] || return 1
  # a caller's own browser needs no headless shell in the image
  [[ "$(PLAYWRIGHT_BROWSERS_PATH="$r/none" AGENT_BROWSER_EXECUTABLE_PATH=/mine sh "$c" 2>/dev/null | cut -d'|' -f1)" == /mine ]] || return 1
  ! env -u AGENT_BROWSER_EXECUTABLE_PATH PLAYWRIGHT_BROWSERS_PATH="$r/none" sh "$c" >/dev/null 2>"$r/err" && grep -q 'no Chromium headless shell' "$r/err"
}
abl="$DIR/image/agent-browser.sh"
ab_launcher_ok "$abl" || fail "agent-browser.sh does not pass the headless shell, the skill guides and no update check, let a caller's value win, or stop when the shell is missing"
for e in 's/AGENT_BROWSER_EXECUTABLE_PATH="\$shell"/AGENT_BROWSER_EXECUTABLE_PATH=\/x/' 's#agent-browser/skill-data}#agent-browser/skills}#' \
    's/AGENT_BROWSER_NO_VERSION_CHECK="\${AGENT_BROWSER_NO_VERSION_CHECK:-1}"/AGENT_BROWSER_NO_VERSION_CHECK=1/' 's/^  \[ -x "\$shell" \] || //' \
    's/^if \[ -z "\${AGENT_BROWSER_EXECUTABLE_PATH:-}" \]; then/if true; then/' 's/^export AGENT_BROWSER_EXECUTABLE_PATH /export /' \
    's/ | tr -d [^)]*)/)/'     's/,,) AGENT_BROWSER_ARGS=--no-sandbox ;;/,,) ;;/' 's/^  \*,--no-sandbox,\*) ;;/  *--no-sandbox*) ;;/' \
    's/AGENT_BROWSER_ARGS,--no-sandbox"/AGENT_BROWSER_ARGS"/' 's/^       \*"\$nl"\*) .*//' 's/^export AGENT_BROWSER_EXECUTABLE_PATH AGENT_BROWSER_ARGS /export AGENT_BROWSER_EXECUTABLE_PATH /' \
    's#^exec /opt/agent-browser/bin/agent-browser#exec /opt/agent-browser/node_modules/agent-browser/bin/agent-browser.js#'; do
  m="$(mutate "$abl" "$e")" || { fail "agent-browser.sh mutant $e is stale"; continue; }
  ! ab_launcher_ok "$m" || fail "agent-browser.sh mutant not caught: $e"
done
# rex-browser.sh on a scratch HOME with a stub agent-browser skills folder (and no Playwright skills): the skill reaches the three
# folders with its own version, a second start does not copy it again, a new version refreshes it, and a developer's own or edited
# folder is left as it is.
ab_skill_ok() {  # ab_skill_ok <rex-browser.sh>
  local r="$scratch/abs.$RANDOM" d ino; mkdir -p "$r/ab/agent-browser" "$r/cl" "$r/home/.kiro/skills/agent-browser" "$r/keep" "$r/nobin"
  echo "ab skill" >"$r/ab/agent-browser/SKILL.md"; echo 9.1 >"$r/ab/VERSION"
  echo mine >"$r/home/.kiro/skills/agent-browser/SKILL.md"
  local run='HOME="$r/home" CLAUDE_CONFIG_DIR="$r/cl" KEEP="$r/keep" TB="$r/none" SK="$r/none" AB_SK="$r/ab" PATH="$r/nobin:$PATH" bash "$1" >/dev/null 2>&1'
  r="$r" bash -c "$run" _ "$1" || return 1
  for d in "$r/cl/skills" "$r/home/.agents/skills"; do
    [[ "$(cat "$d/agent-browser/SKILL.md" 2>/dev/null)" == 'ab skill' && "$(cut -d" " -f1 "$d/agent-browser/.rex-image-skill" 2>/dev/null)" == 9.1 ]] || return 1
  done
  [[ "$(cat "$r/home/.kiro/skills/agent-browser/SKILL.md")" == mine && ! -e "$r/home/.kiro/skills/agent-browser/.rex-image-skill" ]] || return 1
  ino="$(stat -c %i "$r/cl/skills/agent-browser")"; r="$r" bash -c "$run" _ "$1" || return 1
  [[ "$(stat -c %i "$r/cl/skills/agent-browser")" == "$ino" ]] || return 1
  echo edited >"$r/home/.agents/skills/agent-browser/SKILL.md"; echo "ab skill 2" >"$r/ab/agent-browser/SKILL.md"; echo 9.2 >"$r/ab/VERSION"
  r="$r" bash -c "$run" _ "$1" || return 1
  [[ "$(cat "$r/home/.agents/skills/agent-browser/SKILL.md")" == edited && "$(cat "$r/cl/skills/agent-browser/SKILL.md")" == 'ab skill 2' ]] || return 1
  [[ "$(cat "$r/home/.kiro/skills/agent-browser/SKILL.md")" == mine && ! -e "$r/cl/skills/playwright-cli" ]] || return 1
  grep -qF 'SK="${AB_SK:-/opt/rex/agent-browser-skills}" install_skill agent-browser "$d"' "$1"
}
ab_skill_ok "$DIR/image/rex-browser.sh" || fail "rex-browser.sh does not install the agent-browser skill for the six CLIs with its own version, copies it again, or changes a developer's own skill"
for e in 's#SK="\${AB_SK:-/opt/rex/agent-browser-skills}" install_skill agent-browser#install_skill agent-browser#' \
    's#SK="\${AB_SK:-/opt/rex/agent-browser-skills}"#SK="${AB_SK:-/opt/rex/skills}"#' \
    '/agent-browser skill, the same way/{n;s# "\$HOME/.agents/skills"; do#; do#}' '/agent-browser skill, the same way/{n;s#"\$CLAUDE_CONFIG_DIR/skills" ##}'; do
  m="$(mutate "$DIR/image/rex-browser.sh" "$e")" || { fail "agent-browser skill mutant $e is stale"; continue; }
  ! ab_skill_ok "$m" || fail "agent-browser skill mutant not caught: $e"
done
[[ $rc == 0 ]] && echo "OK: agent-browser pinned with both integrities checked and no install script, its launcher on the image's headless shell, its skill installed for the six CLIs without touching a developer's own"

# 20. Ubuntu 24.04 and a developer who can use sudo. The base image is Ubuntu 24.04 from the ECR Public mirror, pinned by digest. Ubuntu's own
# user at uid 1000 is removed before rex is made, the Docker repository and the GTK package are Ubuntu's (noble, libgtk-3-0t64), and
# /etc/sudoers.d/rex gives rex passwordless sudo, syntax-checked in the build. The rex container may escalate (sudo is setuid), has a writable
# root file system (dpkg writes /usr, /etc and /var) and holds exactly the capabilities that were measured, no others. The developer's
# mise installs go to /cache/mise-data (local, fast) with the global config on /workspace/.home and the image's tools found through the shared install dir, and the
# entrypoint makes the config folder before `mise env` reads it. Each condition also runs on a copy with one mistake put in, which must fail.
ubuntu_ok() {  # ubuntu_ok <Dockerfile>
  grep -qE '^FROM public\.ecr\.aws/ubuntu/ubuntu:24\.04@sha256:[0-9a-f]{64}$' "$1" && [[ "$(grep -c '^FROM ' "$1")" == 1 ]] &&
  grep -qF 'https://download.docker.com/linux/ubuntu/gpg' "$1" && grep -qF 'linux/ubuntu noble stable' "$1" &&
  [[ "$(grep -cF '~ubuntu.24.04~noble"' "$1")" == 2 ]] &&
  grep -qF 'apt-get install -y --no-install-recommends libgtk-3-0t64;' "$1" &&
  grep -qE 'jq tmux locales sudo; \\$' "$1" &&
  grep -qE '^RUN \{ getent passwd 1000 \|\| true; \} \| cut -d: -f1 \| xargs -r -n1 userdel -r; \{ getent group 1000 \|\| true; \} \| cut -d: -f1 \| xargs -r -n1 groupdel; \\$' "$1" &&
  awk '/xargs -r -n1 userdel -r/{u=NR} /groupadd -g 1000 rex/{g=NR} END{exit !(g && u < g)}' "$1" &&
  grep -qF "echo 'rex ALL=(ALL:ALL) NOPASSWD: ALL' >/etc/sudoers.d/rex; chmod 0440 /etc/sudoers.d/rex; visudo -c" "$1" &&
  grep -qx 'RUN apt-mark showmanual | sort >/opt/rex/apt-manual-baseline.txt' "$1" && grep -qF 'COPY --chmod=0755 rex-pkgs.sh /usr/local/bin/rex-pkgs' "$1"
}
ubuntu_ok "$df" || fail "the image is not Ubuntu 24.04 pinned by digest with Ubuntu's Docker repository and GTK package, the ubuntu user removed before rex, and a checked sudoers rule for rex"
for e in 's#^FROM public.ecr.aws/ubuntu/ubuntu:24.04@sha256:#FROM public.ecr.aws/ubuntu/ubuntu:24.04\n\# @sha256:#' 's#ubuntu/ubuntu:24.04@#ubuntu/ubuntu:latest@#' 's#@sha256:[0-9a-f]\{64\}$#@sha256:abc#' \
    's#linux/ubuntu noble stable#linux/debian bookworm stable#' 's#linux/ubuntu/gpg#linux/debian/gpg#' 's#~ubuntu.24.04~noble"; \\#~debian.12~bookworm"; \\#' 's#libgtk-3-0t64;#libgtk-3-0;#' \
    's# locales sudo; # locales; #' 's#^RUN { getent passwd 1000 || true; } | cut -d: -f1 | xargs -r -n1 userdel -r; { getent group 1000 || true; } | cut -d: -f1 | xargs -r -n1 groupdel; \\#RUN true; \\#' \
    's#NOPASSWD: ALL#ALL#' 's#; chmod 0440 /etc/sudoers.d/rex; visudo -c#; chmod 0440 /etc/sudoers.d/rex#' 's#^FROM \(.*\)$#FROM \1\nFROM scratch#' \
    's#^RUN apt-mark showmanual | sort >/opt/rex/apt-manual-baseline.txt#RUN true#' 's#COPY --chmod=0755 rex-pkgs.sh /usr/local/bin/rex-pkgs#COPY --chmod=0755 rex-pkgs.sh /usr/local/bin/rex#'; do
  m="$(mutate "$df" "$e")" || { fail "ubuntu mutant $e is stale"; continue; }
  ! ubuntu_ok "$m" || fail "ubuntu mutant not caught: $e"
done
# The user is removed before it is made: swap the two lines' order
m="$scratch/ub-order"; { cat "$df"; echo "RUN getent passwd 1000 | cut -d: -f1 | xargs -r -n1 userdel -r"; } >"$m"
! ubuntu_ok "$m" || fail "ubuntu mutant not caught: the ubuntu user is removed after rex is made"
pod_ok() {  # pod_ok <developer chart folder>: the rex container's securityContext, as rendered
  local out blk; out="$(helm template dev1 "$1" -f "$1/ci/lint-values.yaml" 2>&1)" || return 1
  blk="$(awk '/^        - name: rex$/{f=1} f&&/^          securityContext:$/{g=1} g{print} g&&/^          readinessProbe:$/{exit}' <<<"$out")"
  [[ -n "$blk" ]] && grep -qx '            runAsNonRoot: true' <<<"$blk" && grep -qx '            allowPrivilegeEscalation: true' <<<"$blk" &&
  grep -qx '            readOnlyRootFilesystem: false' <<<"$blk" && grep -qx '              drop: \[ALL\]' <<<"$blk" &&
  grep -qx '              add: \[SETUID, SETGID, CHOWN, DAC_OVERRIDE, FOWNER, AUDIT_WRITE\]' <<<"$blk" &&
  # nothing else escalates: the init container that fixes /tmp stays unprivileged and read-only, and only the dind sidecar is privileged
  [[ "$(grep -c '^            privileged: true$' <<<"$out")" == 1 ]] && [[ "$(grep -c '^            allowPrivilegeEscalation: true$' <<<"$out")" == 1 ]] &&
  [[ "$(grep -c '^            allowPrivilegeEscalation: false$' <<<"$out")" == 1 ]] && [[ "$(grep -c '^            readOnlyRootFilesystem: true$' <<<"$out")" == 2 ]]
}
pod_ok "$DIR/charts/rex-developer" || fail "the rex container is not (allowPrivilegeEscalation true, writable root, drop ALL and add only SETUID, SETGID, CHOWN, DAC_OVERRIDE, FOWNER, AUDIT_WRITE), or another container escalates"
for e in 's/allowPrivilegeEscalation: true/allowPrivilegeEscalation: false/' 's/readOnlyRootFilesystem: false/readOnlyRootFilesystem: true/' 's/drop: \[ALL\]$/drop: []/' \
    's/add: \[SETUID, SETGID, /add: [SETGID, /' 's/add: \[SETUID, SETGID, CHOWN, DAC_OVERRIDE, FOWNER, AUDIT_WRITE\]/add: [SETUID, SETGID, CHOWN, DAC_OVERRIDE, FOWNER, AUDIT_WRITE, SYS_ADMIN]/' \
    's/DAC_OVERRIDE, FOWNER, AUDIT_WRITE\]/DAC_OVERRIDE, AUDIT_WRITE]/' 's/runAsNonRoot: true/runAsNonRoot: false/' \
    '/name: tmp-sticky/,/capabilities/s/allowPrivilegeEscalation: false/allowPrivilegeEscalation: true/' '/name: tmp-sticky/,/capabilities/s/readOnlyRootFilesystem: true/readOnlyRootFilesystem: false/'; do
  c="$scratch/podchart.$RANDOM"; cp -r "$DIR/charts/rex-developer" "$c"; sed -i "$e" "$c/templates/sandbox.yaml"
  cmp -s "$c/templates/sandbox.yaml" "$DIR/charts/rex-developer/templates/sandbox.yaml" && { fail "pod mutant $e is stale"; continue; }
  ! pod_ok "$c" || fail "pod mutant not caught: $e"
done
mise_ok() {  # mise_ok <Dockerfile> <entrypoint>
  local env_blk; env_blk="$(awk '/^ENV MISE_DATA_DIR=\/cache\/mise-data \\$/{f=1} f{print} f&&!/\\$/{exit}' "$1")"
  [[ "$(grep -c '^ENV MISE_DATA_DIR=/opt/mise' "$1")" == 1 ]] && [[ "$(grep -c "^ENV MISE_DATA_DIR=/cache/mise-data" "$1")" == 1 ]] &&
  awk '/^ENV MISE_DATA_DIR=\/opt\/mise/{a=NR} /^ENV MISE_DATA_DIR=\/cache\/mise-data/{b=NR} /^USER /{u=NR} END{exit !(a && b && a < b && b < u)}' "$1" &&
  grep -qx '    MISE_SHARED_INSTALL_DIRS=/opt/mise/installs \\' <<<"$env_blk" &&
  grep -qx '    MISE_GLOBAL_CONFIG_FILE=/workspace/.home/config/mise/config.toml \\' <<<"$env_blk" &&
  grep -qE '^    PATH=/opt/mise/shims:/cache/mise-data/shims:' <<<"$env_blk" &&
  awk '/mkdir -p "\$KEEP\/config\/mise"/{m=NR} /^mise env -s bash >"\$HOME\/.rex-pod-env"$/{e=NR} END{exit !(m && e && m < e)}' "$2"
}
mise_ok "$df" "$ep" || fail "the developer's mise data dir, shared install dir and global config are not set after the image's mise steps, with their shims after the image's, or the entrypoint does not make the config folder before mise env"
for e in 's#^ENV MISE_DATA_DIR=/cache/mise-data \\#ENV MISE_DATA_DIR=/opt/mise \\#' '/MISE_SHARED_INSTALL_DIRS=/d' 's#MISE_SHARED_INSTALL_DIRS=/opt/mise/installs#MISE_SHARED_INSTALL_DIRS=/opt/mise/shims#' \
    's#MISE_GLOBAL_CONFIG_FILE=/workspace/.home/config/mise/config.toml#MISE_GLOBAL_CONFIG_FILE=/home/rex/.config/mise/config.toml#' \
    's#PATH=/opt/mise/shims:/cache/mise-data/shims:#PATH=/cache/mise-data/shims:/opt/mise/shims:#'; do
  m="$(mutate "$df" "$e")" || { fail "mise mutant $e is stale"; continue; }
  ! mise_ok "$m" "$ep" || fail "mise mutant not caught: $e"
done
m="$(mutate "$ep" '/^mkdir -p "\$KEEP\/config\/mise"/d')" && { ! mise_ok "$df" "$m" || fail "mise mutant not caught: the config folder is not made"; } || fail "mise entrypoint mutant is stale"
# The entrypoint carries on without a global mise config that mise cannot read, and leaves the file as it is.
mise_fallback_ok() { grep -qF 'export MISE_GLOBAL_CONFIG_FILE="$HOME/.mise-config-ignored.toml"' "$1" && grep -qF 'if [[ ! -s "$HOME/.rex-pod-env" ]]; then' "$1" &&
  awk '/export MISE_GLOBAL_CONFIG_FILE="\$HOME\/.mise-config-ignored.toml"/{x=NR} /^  mise env -s bash >"\$HOME\/.rex-pod-env" \|\| log /{y=NR} END{exit !(x && y == x + 1)}' "$1"; }
mise_fallback_ok "$ep" || fail "the entrypoint does not fall back to no global mise config when mise cannot read it"
for e in 's#export MISE_GLOBAL_CONFIG_FILE="\$HOME/.mise-config-ignored.toml"#true#' 's#^if \[\[ ! -s "\$HOME/.rex-pod-env" \]\]; then#if false; then#' '/^  mise env -s bash >"\$HOME\/.rex-pod-env" || log /d'; do
  m="$(mutate "$ep" "$e")" || { fail "mise fallback mutant $e is stale"; continue; }
  ! mise_fallback_ok "$m" || fail "mise fallback mutant not caught: $e"
done
# rex-pkgs on a scratch baseline, a stub apt-mark and a config with [tools], [env] and [settings]: it lists the package added since the
# baseline and the [tools] lines only (an [env] value is not for the admin), and says none when there is nothing.
pkgs_ok() {  # pkgs_ok <rex-pkgs.sh>
  local r="$scratch/pk.$RANDOM" out; mkdir -p "$r/bin"; printf 'a\nb\n' >"$r/bin/apt-mark.out"; printf '#!/bin/sh\ncat "%s/bin/apt-mark.out"\n' "$r" >"$r/bin/apt-mark"; chmod +x "$r/bin/apt-mark"
  printf 'a\n' >"$r/base"; printf '[tools]\nhyperfine = "1.19.0"\n\n[env]\nTOKEN_X = "s3cret"\n[settings]\nyes = true\n' >"$r/cfg"
  out="$(PATH="$r/bin:$PATH" REX_PKGS_BASELINE="$r/base" MISE_GLOBAL_CONFIG_FILE="$r/cfg" bash "$1" 2>&1)" || return 1
  grep -qx '  b' <<<"$out" && ! grep -qx '  a' <<<"$out" && grep -qx '  hyperfine = "1.19.0"' <<<"$out" && ! grep -qE 's3cret|TOKEN_X|yes = true' <<<"$out" || return 1
  out="$(PATH="$r/bin:$PATH" REX_PKGS_BASELINE="$r/base" MISE_GLOBAL_CONFIG_FILE="$r/none" bash "$1" 2>&1)" || return 1
  [[ "$(grep -c '^  none$' <<<"$out")" == 1 ]] || return 1
  # an unreadable baseline is an error, not "none"
  ! PATH="$r/bin:$PATH" REX_PKGS_BASELINE="$r/missing" MISE_GLOBAL_CONFIG_FILE="$r/none" bash "$1" >/dev/null 2>&1
}
pkgs_ok "$DIR/image/rex-pkgs.sh" || fail "rex-pkgs does not list the added apt packages and only the [tools] lines of the mise config"
for e in 's#comm -13 "\$base"#comm -12 "$base"#' 's#t = (\$0 ~ /\^\\\[tools\\\]\[\[:space:\]\]\*\$/)#t = 1#' '/^\[\[ -r "\$base" \]\] ||/d'; do
  m="$(mutate "$DIR/image/rex-pkgs.sh" "$e")" || { fail "rex-pkgs mutant $e is stale"; continue; }
  ! pkgs_ok "$m" || fail "rex-pkgs mutant not caught: $e"
done
[[ $rc == 0 ]] && echo "OK: Ubuntu 24.04 pinned by digest with the ubuntu user removed and a checked sudoers rule for rex; the rex container escalates, has a writable root and the six measured capabilities only; the developer's mise installs go to local disk with their config on S3 Files, beside the image's read-only tools"

[[ $rc == 0 ]] && echo "OK: no old user name; image HOME and chart rex.home are both $image_home; login shells open in /workspace; /dev/shm 1Gi; kiro-cli installed and kept; Codex and Kiro CLI trust recorded; Kiro CLI saved on V3; Kiro CLI and OpenCode resume rules; earlier Playwright MCP entries removed from six CLIs, no MCP server in the image; skills, settings, shell, SSH and install prefixes kept on S3 Files; cargo install writable; annotations merged from values; bun, pnpm, uv, Maven and Gradle installs kept; gh pinned, its sign-in kept on S3 Files, git helper added once; pipx pinned and checked, its venvs kept on S3 Files, its caches local; @playwright/cli pinned and checked, the playwright-cli and playwright-trace skills installed for the six CLIs without touching a developer's own"
exit $rc
