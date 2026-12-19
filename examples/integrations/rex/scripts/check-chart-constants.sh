#!/usr/bin/env bash
# No cluster, no AWS. Fails when the blueprint's old user name is still anywhere, when the home
# directory the chart mounts differs from the HOME the image sets, or when a login shell no longer opens in /workspace.
#   ./scripts/check-chart-constants.sh [blueprint folder]     # default: this blueprint
set -euo pipefail
DIR="$(cd "${1:-$(dirname "${BASH_SOURCE[0]}")/..}" && pwd)"
rc=0
# The pod's size is not the caller's: every load_env below starts from the defaults (an exported POD_MEMORY of 2Gi would fail the
# POD_SHM rule, which refuses a /dev/shm not smaller than the pod's memory).
unset POD_MEMORY POD_SHM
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
    grep -q '{name: shm, emptyDir: {medium: Memory, sizeLimit: 2Gi}}' <<<"$rendered" &&
    grep -qF '["chmod", "01777", "/tmp", "/dev/shm"]' <<<"$rendered" ||
    fail "the rendered Sandbox does not give the rex container a 2Gi in-memory /dev/shm with mode 1777"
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
  local blk; blk="$(sed -n '/^RUN curl -fsSL --retry 5 --retry-all-errors --retry-delay 2 -o \/usr\/local\/bin\/pipx /,/^$/p' "$1")"
  [[ "$blk" == *'releases/download/${PIPX_VERSION}/pipx.pyz"; \
    echo "$PIPX_SHA256  /usr/local/bin/pipx" | sha256sum -c -; chmod 0755 /usr/local/bin/pipx; \
    v="$(pipx --version)"; grep -qx "$PIPX_VERSION" <<<"$v"'* ]] && [[ "$(grep -c '/usr/local/bin/pipx' "$1")" == 2 ]] &&
  grep -q '^ARG PIPX_VERSION=[0-9][0-9.]*$' "$1" && grep -q '^ARG PIPX_SHA256=[0-9a-f]\{64\}$' "$1" &&
  grep -q '^    PIPX_HOME=/workspace/.home/pipx \\$' "$1" && grep -q '^    PIPX_BIN_DIR=\$HOME/.local/bin \\$' "$1" &&
  grep -qF '|GH_CONFIG_DIR|PIPX_HOME|PIPX_BIN_DIR)$' "$2" && grep -qF 'for n in bin lib; do persist "local/$n"' "$2"
}
pipx_ok "$df" "$ep" || fail "the image does not install a pinned, checked pipx, or PIPX_HOME and PIPX_BIN_DIR are not the kept folders passed to SSH shells"
! grep -qE 'pip3? install .*pipx|install-pipx|pipx\.pypa\.io/.*install' "$df" || fail "the Dockerfile installs pipx some other way than the checked pipx.pyz"
for e in '/^ARG PIPX_SHA256=/d' 's/sha256sum -c -; chmod 0755 \/usr\/local\/bin\/pipx/true; chmod 0755 \/usr\/local\/bin\/pipx/' \
    's/^ARG PIPX_VERSION=.*/ARG PIPX_VERSION=latest/' '/^    v="$(pipx --version)"; grep/a RUN curl -fsSL -o /usr/local/bin/pipx https://example.invalid/pipx.pyz' \
    's#^    echo "\$PIPX_SHA256 .*#    true; chmod 0755 /usr/local/bin/pipx; \\#' \
    's#^    v="\$(pipx --version)"; grep -qx "\$PIPX_VERSION" <<<"\$v"#    v="$(pipx --version)"; grep -qx "$PIPX_VERSION" <<<"$v"; cp /dev/null /usr/local/bin/pipx#' 's/^    PIPX_HOME=.*/    PIPX_X=1 \\/' 's#^    PIPX_HOME=.*#    PIPX_HOME=/home/rex/.local/pipx \\#' \
    's/^    PIPX_BIN_DIR=.*/    PIPX_X=2 \\/' 's/^    PIPX_BIN_DIR=.*/    PIPX_BIN_DIR=\/cache\/bin \\/' '/pipx --version)"; grep/d'; do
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
  grep -qF 'apt-get install -y --no-install-recommends libgtk-3-0t64 libnss3 libgbm1 libasound2t64;' "$1" &&
  grep -qE 'jq tmux sudo bind9-dnsutils; \\$' "$1" &&
  grep -qE '^RUN \{ getent passwd 1000 \|\| true; \} \| cut -d: -f1 \| xargs -r -n1 userdel -r; \{ getent group 1000 \|\| true; \} \| cut -d: -f1 \| xargs -r -n1 groupdel; \\$' "$1" &&
  awk '/xargs -r -n1 userdel -r/{u=NR} /groupadd -g 1000 rex/{g=NR} END{exit !(g && u < g)}' "$1" &&
  grep -qF "echo 'rex ALL=(ALL:ALL) NOPASSWD: ALL' >/etc/sudoers.d/rex; chmod 0440 /etc/sudoers.d/rex; visudo -c" "$1" &&
  grep -qx 'RUN apt-mark showmanual | sort >/opt/rex/apt-manual-baseline.txt' "$1" && grep -qF 'COPY --chmod=0755 rex-pkgs.sh /usr/local/bin/rex-pkgs' "$1"
}
ubuntu_ok "$df" || fail "the image is not Ubuntu 24.04 pinned by digest with Ubuntu's Docker repository and GTK package, the ubuntu user removed before rex, and a checked sudoers rule for rex"
for e in 's#^FROM public.ecr.aws/ubuntu/ubuntu:24.04@sha256:#FROM public.ecr.aws/ubuntu/ubuntu:24.04\n\# @sha256:#' 's#ubuntu/ubuntu:24.04@#ubuntu/ubuntu:latest@#' 's#@sha256:[0-9a-f]\{64\}$#@sha256:abc#' \
    's#linux/ubuntu noble stable#linux/debian bookworm stable#' 's#linux/ubuntu/gpg#linux/debian/gpg#' 's#~ubuntu.24.04~noble"; \\#~debian.12~bookworm"; \\#' 's#libgtk-3-0t64 libnss3#libgtk-3-0 libnss3#' 's# libgbm1 # #' \
    's# tmux sudo bind9-dnsutils; # tmux; #' 's#^RUN { getent passwd 1000 || true; } | cut -d: -f1 | xargs -r -n1 userdel -r; { getent group 1000 || true; } | cut -d: -f1 | xargs -r -n1 groupdel; \\#RUN true; \\#' \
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

# 21. Web search for the six CLIs through the blueprint's search proxy. The platform chart makes Gateway rex-search (its own proxy, a
# ClusterIP Service, listener for HTTPRoute only) with a backend that signs for AgentCore, only when webSearch.enabled; the developer chart
# sets REX_SEARCH_URL only then. rex-websearch.sh writes each CLI's entry on a scratch HOME: Claude Code, OpenCode, Oh My Pi and Kiro CLI a
# JSON entry, Codex a marked TOML table, Pi a skill; a second start changes nothing, a developer's own entry, edited skill or file that is not
# JSON stays, and web search off removes only what the script wrote. The two IAM documents name only the actions the page shows.
ws_chart_ok() {  # ws_chart_ok <platform chart folder>
  local on off
  on="$(helm template p "$1" --set webSearch.enabled=true --set webSearch.gatewayId=rex-web-search-abc 2>&1)" || return 1
  off="$(helm template p "$1" 2>&1)" || return 1
  ! grep -q 'rex-search' <<<"$off" && ! grep -q 'AgentgatewayBackend' <<<"$off" &&
  grep -q '^  name: rex-search$' <<<"$on" && [[ "$(grep -c '^kind: Gateway$' <<<"$on")" == 2 ]] &&
  [[ "$(awk '/^kind: AgentgatewayParameters$/{f=1} f&&/name: rex-search/{g=1} g&&/type: ClusterIP/{print "x"; exit}' <<<"$on")" == x ]] &&
  grep -q 'host: rex-web-search-abc.gateway.bedrock-agentcore.us-west-2.amazonaws.com' <<<"$on" &&
  grep -q 'prefixMode: Never' <<<"$on" && grep -q 'sessionRouting: Stateless' <<<"$on" && grep -q 'serviceName: bedrock-agentcore' <<<"$on" &&
  grep -q 'path: /mcp' <<<"$on" && grep -q 'value: /mcp' <<<"$on" && grep -q 'kind: HTTPRoute' <<<"$on" &&
  ! grep -qE 'type: (LoadBalancer|NodePort)|kind: Ingress' <<<"$on" &&
  ! helm template p "$1" --set webSearch.enabled=true >/dev/null 2>&1
}
ws_chart_ok "$DIR/charts/rex-platform" || fail "the rex-platform chart does not make the search proxy (ClusterIP, HTTPRoute listener, stateless MCP backend with SigV4 for bedrock-agentcore) only when webSearch.enabled, or accepts it without a gateway id"
for e in 's/type: ClusterIP/type: LoadBalancer/' 's/prefixMode: Never/prefixMode: Always/' 's/sessionRouting: Stateless/sessionRouting: Stateful/' 's/serviceName: bedrock-agentcore/serviceName: bedrock/' \
    's/^{{- if .Values.webSearch.enabled }}$/{{- if true }}/' 's/^{{- if not (regexMatch .*$/{{- if false }}/' 's/value: \/mcp/value: \/other/' 's/kind: HTTPRoute$/kind: GRPCRoute/'; do
  c="$scratch/wschart.$RANDOM"; cp -r "$DIR/charts/rex-platform" "$c"; sed -i "$e" "$c/templates/websearch.yaml"
  cmp -s "$c/templates/websearch.yaml" "$DIR/charts/rex-platform/templates/websearch.yaml" && { fail "web search chart mutant $e is stale"; continue; }
  ! ws_chart_ok "$c" || fail "web search chart mutant not caught: $e"
done
ws_dev_ok() {  # ws_dev_ok <developer chart folder>
  local on off
  on="$(helm template dev1 "$1" -f "$1/ci/lint-values.yaml" --set webSearch.enabled=true 2>&1)" || return 1
  off="$(helm template dev1 "$1" -f "$1/ci/lint-values.yaml" 2>&1)" || return 1
  grep -qF 'name: REX_SEARCH_URL, value: "http://rex-search.default.svc.cluster.local/mcp"' <<<"$on" && ! grep -q 'REX_SEARCH_URL' <<<"$off" &&
  ! helm template dev1 "$1" -f "$1/ci/lint-values.yaml" --set webSearch.enabled=yes >/dev/null 2>&1
}
ws_dev_ok "$DIR/charts/rex-developer" || fail "the developer chart does not set REX_SEARCH_URL (the rex-search Service) only when webSearch.enabled"
for e in 's/{{- if .Values.webSearch.enabled }}/{{- if true }}/' 's/rex-search\./rex-gateway./'; do
  c="$scratch/wsdev.$RANDOM"; cp -r "$DIR/charts/rex-developer" "$c"; sed -i "$e" "$c/templates/sandbox.yaml"
  cmp -s "$c/templates/sandbox.yaml" "$DIR/charts/rex-developer/templates/sandbox.yaml" && { fail "web search developer chart mutant $e is stale"; continue; }
  ! ws_dev_ok "$c" || fail "web search developer chart mutant not caught: $e"
done
# The IAM documents: the proxy's role may invoke one gateway and nothing else; the gateway's role, its own account's gateways and the one search tool.
ws_iam_ok() {  # ws_iam_ok <proxy policy> <gateway policy> <gateway trust>
  [[ "$(jq -c '[.Statement[] | [.Action, .Resource]]' "$1")" == '[["bedrock-agentcore:InvokeGateway","<WS_GATEWAY_ARN>"]]' ]] &&
  [[ "$(jq -c '[.Statement[] | [.Action, .Resource]]' "$2")" == '[["bedrock-agentcore:InvokeGateway","arn:aws:bedrock-agentcore:<AWS_REGION>:<ACCOUNT_ID>:gateway/*"],["bedrock-agentcore:InvokeWebSearch","arn:aws:bedrock-agentcore:<AWS_REGION>:aws:tool/web-search.v1"]]' ]] &&
  [[ "$(jq -c '.Statement[0] | [.Principal.Service, .Condition.StringEquals["aws:SourceAccount"], .Condition.ArnLike["aws:SourceArn"]]' "$3")" == '["bedrock-agentcore.amazonaws.com","<ACCOUNT_ID>","arn:aws:bedrock-agentcore:<AWS_REGION>:<ACCOUNT_ID>:gateway/*"]' ]]
}
ws_iam_ok "$DIR/deploy/websearch-proxy-policy.json" "$DIR/deploy/websearch-gateway-policy.json" "$DIR/deploy/websearch-gateway-trust.json" ||
  fail "the web search IAM documents are not: proxy role InvokeGateway on the one gateway; gateway role InvokeGateway on the account's gateways and InvokeWebSearch on the tool; trust limited to this account's gateways"
for e in 's/"bedrock-agentcore:InvokeGateway"/["bedrock-agentcore:InvokeGateway", "bedrock-agentcore:*"]/' 's/<WS_GATEWAY_ARN>/*/'; do
  m="$(mutate "$DIR/deploy/websearch-proxy-policy.json" "$e")" || { fail "web search policy mutant $e is stale"; continue; }
  ! ws_iam_ok "$m" "$DIR/deploy/websearch-gateway-policy.json" "$DIR/deploy/websearch-gateway-trust.json" || fail "web search policy mutant not caught: $e"
done
for e in 's/"bedrock-agentcore:InvokeWebSearch"/["bedrock-agentcore:InvokeWebSearch", "bedrock-agentcore:*"]/' 's/tool\/web-search.v1/tool\/*/' 's/gateway\/\*/*/'; do
  m="$(mutate "$DIR/deploy/websearch-gateway-policy.json" "$e")" || { fail "web search gateway policy mutant $e is stale"; continue; }
  ! ws_iam_ok "$DIR/deploy/websearch-proxy-policy.json" "$m" "$DIR/deploy/websearch-gateway-trust.json" || fail "web search gateway policy mutant not caught: $e"
done
for e in 's/"aws:SourceAccount": "<ACCOUNT_ID>"/"aws:SourceAccount": "x"/' 's/"ArnLike": {"aws:SourceArn": "[^"]*"}/"ArnLike": {}/'; do
  m="$(mutate "$DIR/deploy/websearch-gateway-trust.json" "$e")" || { fail "web search trust mutant $e is stale"; continue; }
  ! ws_iam_ok "$DIR/deploy/websearch-proxy-policy.json" "$DIR/deploy/websearch-gateway-policy.json" "$m" || fail "web search trust mutant not caught: $e"
done
# The scripts: every AWS resource is marked, the target goes before the gateway and the association before the roles, and a skipped step fails the clean up.
wsh="$DIR/scripts/websearch.sh"
ws_script_ok() {  # ws_script_ok <websearch.sh> <setup.sh> <clean.sh>
  [[ "$(grep -c -e '--tags "\$TAGS_MAP"' -e '--tags "\${TAGS_IAM\[@\]}"' "$1")" == 3 ]] &&
  grep -q 'require_mark "role \$role"' "$1" && grep -q 'require_mark "AgentCore gateway \$id"' "$1" && grep -q 'require_mark "Pod Identity association \$assoc"' "$1" &&
  awk '/ws_agentcore delete-gateway-target/{t=NR} /ws_agentcore delete-gateway --gateway-identifier/{g=NR} /aws eks delete-pod-identity-association/{a=NR} /ws_delete_role "\$WS_PROXY_ROLE"/{p=NR} /ws_delete_role "\$WS_GW_ROLE"/{r=NR} END{exit !(t && g && a && p && r && t < g && g < a && a < p && p < r)}' "$1" &&
  grep -q 'return "\$WS_BAD"' "$1" && grep -qF 'WS_CONNECTOR_REGIONS="us-west-2 eu-central-1 ap-southeast-1"' "$1" &&
  grep -qF 'ws_delete_role "$WS_GW_ROLE" gateway $keep_gw' "$1" && grep -qF '| sed "s|gateway/\*|gateway/$id|" >"$TMP_DIR/websearch-gateway-trust-exact' "$1" && grep -qF '[[ "$id" == None ]] || sed -i "s|gateway/\*|gateway/$id|"' "$1" && grep -qF 'is still being deleted"; keep_proxy=1' "$1" && grep -qF 'ws_delete_role "$WS_PROXY_ROLE" invoke-gateway $keep_proxy' "$1" && grep -q 'in .env to go without it' "$1" &&
  grep -qF 'rollout restart deployment/rex-search' "$2" && grep -qF 'WS_RESTART=1' "$1" &&
  awk '/^ws_up$/{u=NR} /hm_install "\$PLATFORM_RELEASE"/{h=NR} END{exit !(u && h && u < h)}' "$2" && grep -q 'ws_down || rc=1' "$3"
}
ws_script_ok "$wsh" "$DIR/scripts/setup.sh" "$DIR/scripts/clean.sh" || fail "websearch.sh, setup.sh or clean.sh: a web search resource is not marked ManagedBy=rex and auto-delete=no, is reused or deleted without the mark, is made after the proxy release, is deleted out of order (target, gateway, association, roles), or a skipped step does not fail the clean up"
for e in 's#| sed "s|gateway/[^|]*|gateway/$id|" >"$TMP_DIR/websearch-gateway-trust-exact#| cat >"$TMP_DIR/websearch-gateway-trust-exact#' '/^  \[\[ "\$id" == None \]\] || sed -i/d' '/is still being deleted"; keep_proxy=1/s/keep_proxy=1/true/' '/--tags "\$TAGS_MAP"/s/"\$TAGS_MAP"/ManagedBy=rex,auto-delete=no/' '/--tags "\${TAGS_IAM\[@\]}"/s/"\${TAGS_IAM\[@\]}"/Key=ManagedBy,Value=rex Key=auto-delete,Value=no/' 's/require_mark "AgentCore gateway \$id" "\$mark"/true/' 's/require_mark "role \$role"/true "role"/' 's/^  ws_delete_role "\$WS_GW_ROLE" gateway \$keep_gw/  ws_delete_role "$WS_GW_ROLE" gateway 0/' 's/return "\$WS_BAD"/return 0/' \
    's/^WS_CONNECTOR_REGIONS=.*/WS_CONNECTOR_REGIONS="$AWS_REGION"/'; do
  m="$(mutate "$wsh" "$e")" || { fail "websearch.sh mutant $e is stale"; continue; }
  ! ws_script_ok "$m" "$DIR/scripts/setup.sh" "$DIR/scripts/clean.sh" || fail "websearch.sh mutant not caught: $e"
done
for e in '/rollout restart deployment\/rex-search/d' 's/^ws_up$/true/' 's/^ws_up$/ws_up; true/;/hm_install "\$PLATFORM_RELEASE"/{h;d};$G'; do
  m="$(mutate "$DIR/scripts/setup.sh" "$e")" || { fail "setup.sh web search mutant $e is stale"; continue; }
  ! ws_script_ok "$wsh" "$m" "$DIR/scripts/clean.sh" || fail "setup.sh web search mutant not caught: $e"
done
m="$(mutate "$DIR/scripts/clean.sh" 's/^  ws_down || rc=1/  ws_down/')" && { ! ws_script_ok "$wsh" "$DIR/scripts/setup.sh" "$m" || fail "clean.sh web search mutant not caught: the result of ws_down is dropped"; } || fail "clean.sh web search mutant is stale"
# rex-websearch.sh on a scratch HOME.
wsk="$scratch/wsk"; mkdir -p "$wsk/web-search"   # the image's skills folder: the Dockerfile renames skill-body.md to SKILL.md
cp "$DIR/image/websearch-skills/web-search/skill-body.md" "$wsk/web-search/SKILL.md"; cp "$DIR/image/websearch-skills/VERSION" "$wsk/VERSION"
ws_run() {  # ws_run <script> <REX_SEARCH_URL>
  ( cd "$scratch" && HOME="$wsr/home" CLAUDE_CONFIG_DIR="$wsr/cl" KEEP="$wsr/keep" SK="$wsk" REX_SEARCH_URL="$2" bash "$1" >/dev/null 2>&1 )
}
ws_sum() { find "$wsr" -type f -not -name '*.lock' -printf '%P %m\n' | sort | xargs -I{} sh -c 'echo "{}"; cat "$1/$(echo "{}" | cut -d" " -f1)"' _ "$wsr" 2>/dev/null | sha256sum; }
ws_entries_ok() {  # ws_entries_ok <rex-websearch.sh>
  local u=http://rex-search.rex.svc.cluster.local/mcp other=http://example.com/mcp
  wsr="$scratch/wsr.$RANDOM"; mkdir -p "$wsr/home/.codex" "$wsr/home/.config/opencode" "$wsr/cl" "$wsr/keep/omp/agent"
  echo '{"hasCompletedOnboarding": true}' >"$wsr/cl/.claude.json"; echo '{"model": "x"}' >"$wsr/home/.config/opencode/opencode.json"
  printf 'model = "m"\n[tools]\nweb_search = false\n' >"$wsr/home/.codex/config.toml"
  ws_run "$1" "$u" || return 1
  [[ "$(jq -c '.mcpServers.websearch' "$wsr/cl/.claude.json")" == "{\"type\":\"http\",\"url\":\"$u\"}" && "$(jq -c .permissions.deny "$wsr/cl/settings.json")" == '["WebSearch"]' &&
     "$(jq -c '[.mcp.websearch, .websearch, .model]' "$wsr/home/.config/opencode/opencode.json")" == "[{\"type\":\"remote\",\"url\":\"$u\",\"enabled\":true},false,\"x\"]" &&
     "$(jq -c '.mcpServers.websearch' "$wsr/keep/omp/agent/mcp.json")" == "{\"type\":\"http\",\"url\":\"$u\"}" &&
     ! -e "$wsr/home/.kiro/settings/mcp.json" &&
     "$(grep -c '^\[mcp_servers.websearch\]$' "$wsr/home/.codex/config.toml")" == 1 ]] && grep -qx "url = \"$u\"" "$wsr/home/.codex/config.toml" && [[
     "$(head -3 "$wsr/home/.codex/config.toml")" == $'model = "m"\n[tools]\nweb_search = false' && -z "$(sed -n 4p "$wsr/home/.codex/config.toml")" && "$(sed -n 5p "$wsr/home/.codex/config.toml")" == '# >>> rex-pod-websearch:'* &&
     "$(cut -d' ' -f1 "$wsr/home/.pi/agent/skills/web-search/.rex-image-skill")" == "$(cat "$DIR/image/websearch-skills/VERSION")" ]] || return 1
  local s1; s1="$(ws_sum)"; ws_run "$1" "$u" || return 1; [[ "$(ws_sum)" == "$s1" ]] || return 1       # a second start changes nothing
  ws_run "$1" "${u/rex/dev2}" || return 1; ws_run "$1" "${u/rex./rex-b.}"                               # another namespace replaces our entries only
  [[ "$(jq -r '.mcpServers.websearch.url' "$wsr/cl/.claude.json")" == "http://rex-search.rex-b.svc.cluster.local/mcp" && "$(grep -c '^url = ' "$wsr/home/.codex/config.toml")" == 1 ]] || return 1
  ws_run "$1" "$u" || return 1
  # off: our entries go, the developer's other settings stay
  ws_run "$1" "" || return 1
  [[ "$(jq -c '.mcpServers' "$wsr/cl/.claude.json")" == '{}' && "$(jq -c 'has("mcp") and (.mcp | has("websearch"))' "$wsr/home/.config/opencode/opencode.json")" == false &&
     "$(jq -c '.mcpServers' "$wsr/keep/omp/agent/mcp.json")" == '{}' ]] && ! grep -q 'mcp_servers' "$wsr/home/.codex/config.toml" && [[ ! -e "$wsr/home/.pi/agent/skills/web-search" ]] || return 1
  # the developer's own entries, a skill with no marker and an edited skill, a file that is not JSON, and their own Codex table: all stay, on and off
  wsr="$scratch/wsd.$RANDOM"; mkdir -p "$wsr/home/.codex" "$wsr/home/.config/opencode" "$wsr/home/.pi/agent/skills/web-search" "$wsr/cl" "$wsr/keep/omp/agent"
  echo "{\"mcpServers\": {\"websearch\": {\"type\": \"http\", \"url\": \"$other\"}}}" >"$wsr/cl/.claude.json"
  echo "{\"mcp\": {\"websearch\": {\"type\": \"remote\", \"url\": \"$other\"}}, \"websearch\": true}" >"$wsr/home/.config/opencode/opencode.json"
  echo 'not json' >"$wsr/keep/omp/agent/mcp.json"
  printf '[mcp_servers.websearch]\nurl = "%s"\n' "$other" >"$wsr/home/.codex/config.toml"; echo mine >"$wsr/home/.pi/agent/skills/web-search/SKILL.md"
  ws_run "$1" "$u" || return 1
  [[ "$(jq -r '.mcpServers.websearch.url' "$wsr/cl/.claude.json")" == "$other" && "$(jq -r '.mcp.websearch.url, .websearch' "$wsr/home/.config/opencode/opencode.json" | tr '\n' ' ')" == "$other true " &&
     "$(cat "$wsr/keep/omp/agent/mcp.json")" == 'not json' &&
     "$(cat "$wsr/home/.codex/config.toml")" == "$(printf '[mcp_servers.websearch]\nurl = "%s"' "$other")" && "$(cat "$wsr/home/.pi/agent/skills/web-search/SKILL.md")" == mine ]] || return 1
  ws_run "$1" "" || return 1
  [[ "$(jq -r '.mcpServers.websearch.url' "$wsr/cl/.claude.json")" == "$other" && "$(cat "$wsr/keep/omp/agent/mcp.json")" == 'not json' &&
     "$(cat "$wsr/home/.pi/agent/skills/web-search/SKILL.md")" == mine ]] || return 1
  # an installed skill the developer then edited stays, on and off
  rm -r "$wsr/home/.pi/agent/skills/web-search"; ws_run "$1" "$u" || return 1; echo edited >>"$wsr/home/.pi/agent/skills/web-search/SKILL.md"
  local ed; ed="$(cat "$wsr/home/.pi/agent/skills/web-search/SKILL.md")"; ws_run "$1" "" || return 1
  [[ "$(cat "$wsr/home/.pi/agent/skills/web-search/SKILL.md")" == "$ed" ]] || return 1
  # a Codex file with one marker line and no other is left as it is
  wsr="$scratch/wsm.$RANDOM"; mkdir -p "$wsr/home/.codex" "$wsr/cl"; echo '{}' >"$wsr/cl/.claude.json"
  printf 'model = "m"\n# >>> rex-pod-websearch: x\n' >"$wsr/home/.codex/config.toml"
  ws_run "$1" "$u" || return 1; [[ "$(cat "$wsr/home/.codex/config.toml")" == $'model = "m"\n# >>> rex-pod-websearch: x' ]] || return 1
  printf 'model = "m"\n# <<< rex-pod-websearch <<<\n' >"$wsr/home/.codex/config.toml"
  ws_run "$1" "$u" || return 1; [[ "$(cat "$wsr/home/.codex/config.toml")" == $'model = "m"\n# <<< rex-pod-websearch <<<' ]] || return 1
  # a Codex file with a multi-line string is left as it is, even when the string holds a marker-like line
  printf 'note = """\n# >>> rex-pod-websearch: x\n# <<< rex-pod-websearch <<<\n"""\n' >"$wsr/home/.codex/config.toml"; local ml; ml="$(cat "$wsr/home/.codex/config.toml")"
  ws_run "$1" "$u" || return 1; [[ "$(cat "$wsr/home/.codex/config.toml")" == "$ml" ]] || return 1
  # a value that is not a rex-search address writes nothing
  wsr="$scratch/wsx.$RANDOM"; mkdir -p "$wsr/cl"; echo '{}' >"$wsr/cl/.claude.json"
  ws_run "$1" "$other"; [[ "$(cat "$wsr/cl/.claude.json")" == '{}' && ! -e "$wsr/cl/settings.json" ]]
}
ws_entries_ok "$DIR/image/rex-websearch.sh" || fail "rex-websearch.sh does not write the six CLIs' web search entries, changes something on a second start, changes a developer's own entry, skill or file, or does not remove only its own when web search is off"
for e in 's/elif \$cur == null or \$ours then setpath(\$p; \$w)/elif true then setpath($p; $w)/' 's/| if \$w == null then (if \$ours then delpaths(\[\$p\]) else . end)/| if $w == null then delpaths([$p])/' \
    's/^\[\[ -z "\$URL" || "\$URL" =~ \$OURS \]\] || /true || /' "s/^OURS='.*/OURS='.'/" 's/jq .\.websearch = false. "\$oc_real"/jq . "$oc_real"/' \
    's/ and (has("websearch") | not)//' 's/\[\[ -n "\$mark" \&\& "\${mark#\* }" == "\$(skill_hash "\$to")" \]\] \&\& rm -rf/[[ -n "$mark" ]] \&\& rm -rf/' \
   's/if grep -q .\^\[\[:space:\]\]\*\\\[mcp_servers\\\.websearch\[\]\.\]. <<<"\$rest"; then/if false; then/' \
    's#\*\$.\\n\\n.) sep= ;;#*) sep= ;;#' 's#"\$s" == "\$e" \&\& "\$s" -le 1#"$s" -le 1#' '/^  entry "\$cl\/.claude.json" /d'; do
  m="$(mutate "$DIR/image/rex-websearch.sh" "$e")" || { fail "rex-websearch.sh mutant $e is stale"; continue; }
  ! ws_entries_ok "$m" || fail "rex-websearch.sh mutant not caught: $e"
done
# The wiring: the image carries the script, the helper and the skill; the entrypoint runs the script after the CLIs' own configuration and the browser tools.
ws_wire_ok() {  # ws_wire_ok <Dockerfile> <entrypoint>
  grep -q '^COPY --chmod=0755 rex-websearch.sh /opt/rex/$' "$1" && grep -q '^COPY --chmod=0755 web-search.sh /usr/local/bin/web-search$' "$1" &&
  grep -q '^COPY websearch-skills/ /opt/rex/websearch-skills/$' "$1" && grep -q 'mv /opt/rex/websearch-skills/web-search/skill-body.md /opt/rex/websearch-skills/web-search/SKILL.md' "$1" && grep -qF "printf 'web_search:\\n  enabled: false\\n' >>\"\$PI_CONFIG_FILES\"" "$2" &&
  awk '/^\/opt\/rex\/rex-browser.sh$/{b=NR} /^\/opt\/rex\/rex-websearch.sh$/{w=NR} /^\/usr\/sbin\/sshd /{s=NR} END{exit !(b && w && s && b < w && w < s)}' "$2"
}
ws_wire_ok "$df" "$ep" || fail "the image does not carry rex-websearch.sh, web-search and the web-search skill, or the entrypoint does not run rex-websearch.sh after rex-browser.sh and before sshd"
for e in '/^COPY --chmod=0755 rex-websearch.sh/d' '/^COPY --chmod=0755 web-search.sh/d' '/^COPY websearch-skills\//d' 's#web-search/skill-body.md /opt#web-search/skill.md /opt#'; do
  m="$(mutate "$df" "$e")" || { fail "web search image mutant $e is stale"; continue; }
  ! ws_wire_ok "$m" "$ep" || fail "web search image mutant not caught: $e"
done
m="$(mutate "$ep" "/^\[\[ -z \"\${REX_SEARCH_URL:-}\" \]\] || printf 'web_search/d")" && { ! ws_wire_ok "$df" "$m" || fail "web search entrypoint mutant not caught: omp's own search stays on"; } || fail "web search omp mutant is stale"
m="$(mutate "$ep" '/^\/opt\/rex\/rex-websearch.sh$/d')" && { ! ws_wire_ok "$df" "$m" || fail "web search entrypoint mutant not caught: the script is not run"; } || fail "web search entrypoint mutant is stale"
# web-search with a stub curl: one tools/call to REX_SEARCH_URL, results as text, an error is an error, and no URL is a clear stop.
ws_helper_ok() {  # ws_helper_ok <web-search.sh>
  local r="$scratch/wsh.$RANDOM" out; mkdir -p "$r/bin"
  printf '#!/bin/sh\ncat "%s/reply"\necho "$*" >"%s/args"\n' "$r" "$r" >"$r/bin/curl"; chmod +x "$r/bin/curl"
  printf 'data: {"jsonrpc":"2.0","id":1,"result":{"content":[{"type":"text","text":"{\\"results\\":[{\\"title\\":\\"T1\\",\\"url\\":\\"https://x.test/1\\",\\"text\\":\\"a\\\\nb\\"}]}"}]}}\n' >"$r/reply"
  out="$(PATH="$r/bin:$PATH" REX_SEARCH_URL=http://s/mcp sh "$1" "q one" 3 2>&1)" || return 1
  [[ "$out" == $'- T1\n  https://x.test/1\n  a b' ]] && grep -q 'web-search___WebSearch' "$r/args" && grep -q '"maxResults":3' "$r/args" && grep -q 'http://s/mcp' "$r/args" || return 1
  printf 'data: {"jsonrpc":"2.0","id":1,"result":{"isError":true,"content":[{"type":"text","text":"denied"}]}}\n' >"$r/reply"
  out="$(PATH="$r/bin:$PATH" REX_SEARCH_URL=http://s/mcp sh "$1" q 2>&1)" && return 1; grep -q 'web-search: denied' <<<"$out" || return 1
  out="$(env -u REX_SEARCH_URL PATH="$r/bin:$PATH" sh "$1" q 2>&1)" && return 1; grep -q 'REX_SEARCH_URL is not set' <<<"$out" || return 1
  out="$(PATH="$r/bin:$PATH" REX_SEARCH_URL=http://s/mcp sh "$1" q 'x;y' 2>&1)" && return 1; grep -q 'must be a number' <<<"$out" || return 1
  for n in 0 26; do out="$(PATH="$r/bin:$PATH" REX_SEARCH_URL=http://s/mcp sh "$1" q "$n" 2>&1)" && return 1; grep -q 'from 1 to 25' <<<"$out" || return 1; done
  out="$(PATH="$r/bin:$PATH" REX_SEARCH_URL=http://s/mcp sh "$1" "$(printf 'x%.0s' $(seq 1 201))" 2>&1)" && return 1; grep -q 'longer than 200' <<<"$out" || return 1
  grep -q -- '-- http://s/mcp' "$r/args" || return 1
  # a "data:" line with no space after the colon is read; an empty reply is an error, not zero results
  printf 'data:{"jsonrpc":"2.0","id":1,"result":{"content":[{"type":"text","text":"{\\"results\\":[{\\"title\\":\\"T2\\",\\"url\\":\\"u\\"}]}"}]}}\n' >"$r/reply"
  out="$(PATH="$r/bin:$PATH" REX_SEARCH_URL=http://s/mcp sh "$1" q 2>&1)" || return 1; grep -q '^- T2$' <<<"$out" || return 1
  : >"$r/reply"; out="$(PATH="$r/bin:$PATH" REX_SEARCH_URL=http://s/mcp sh "$1" q 2>&1)" && return 1; grep -q 'sent no result' <<<"$out"
}
ws_helper_ok "$DIR/image/web-search.sh" || fail "web-search.sh does not post one tools/call for web-search___WebSearch to REX_SEARCH_URL, print the results, stop on an error, or stop with no URL"
for e in 's/web-search___WebSearch/web-search/' 's/maxResults: \$n/maxResults: 5/' 's/\[ -n "\${REX_SEARCH_URL:-}" \] || //' 's/elif .result.isError then.*$/elif false then "x" | halt_error(1)/' "s/\\\\[0:300\\]/.[0:3]/" '/^\[ "\$n" -ge 1 \]/d' 's#data: \*//p#data: //p#' '/^\[ -n "\$json" \]/d' '/^\[ "\${#q}" -le 200 \]/d' 's/--data "\$body" -- "\$REX_SEARCH_URL"/--data "$body" "$REX_SEARCH_URL"/'; do
  m="$(mutate "$DIR/image/web-search.sh" "$e")" || { fail "web-search.sh mutant $e is stale"; continue; }
  ! ws_helper_ok "$m" || fail "web-search.sh mutant not caught: $e"
done
[[ $rc == 0 ]] && echo "OK: web search: the search proxy and its IAM documents, the scripts' marks and order, the entries written, kept and removed, the skill and the helper"


# 22. The pod's disks. The developer's Sandbox sizes the guest's own disk with the rex container's ephemeral-storage (measured:
# emptyDir.sizeLimit is not enforced in the guest, ephemeral-storage is), gives /cache and /var/lib/docker a block volume of
# their own (a generic ephemeral volume of the sizes in values) and keeps the other folders on the guest's disk. The sizes are
# whole Gi or Ti in the chart's schema and in common.sh, with the same defaults in values.yaml, common.sh and .env.example; the
# StorageClass is chosen, never changed. Each condition also runs on a copy with one mistake put in, which must fail.
disk_chart_ok() {  # disk_chart_ok <chart folder>
  local c="$1" lv="$1/ci/lint-values.yaml" out v
  out="$(helm template dev1 "$c" -f "$lv" --set disk.size=3Gi --set disk.cache=7Gi --set disk.docker=9Gi --set disk.storageClass=my-gp3 2>&1)" || return 1
  [[ "$(grep -c 'ephemeral-storage: 3Gi' <<<"$out")" == 2 ]] || return 1       # request and limit of the rex container
  [[ "$(awk '/^        - name: cache$/{f=1;next} /^        - /{f=0} f' <<<"$out" | grep -c 'storage: 7Gi')" == 1 ]] || return 1
  [[ "$(awk '/^        - name: docker-data$/{f=1;next} /^        - /{f=0} f' <<<"$out" | grep -c 'storage: 9Gi')" == 1 ]] || return 1
  [[ "$(grep -c 'storageClassName: "my-gp3"' <<<"$out")" == 2 && "$(grep -c 'accessModes: \[ReadWriteOnce\]' <<<"$out")" == 2 ]] || return 1
  # the small folders stay emptyDirs on the guest's disk, and nothing but /dev/shm has a sizeLimit (the guest does not enforce one)
  for v in data home tmp docker-run docker-sock docker-config; do grep -q "{name: $v, emptyDir: {}}" <<<"$out" || return 1; done
  [[ "$(grep -c 'sizeLimit' <<<"$out")" == 1 ]] || return 1
  # the defaults
  out="$(helm template dev1 "$c" -f "$lv" 2>&1)" || return 1
  grep -q 'ephemeral-storage: 10Gi' <<<"$out" && grep -q 'storage: 20Gi' <<<"$out" && grep -q 'storage: 40Gi' <<<"$out" || return 1
  # a size that is not whole Gi or Ti, and a missing or malformed class, are refused; Ti is accepted
  for v in disk.size disk.cache disk.docker; do
    for bad in 40GB 1.5Gi 0Gi -1Gi 10G 10 Gi ""; do ! helm template dev1 "$c" -f "$lv" --set-string "$v=$bad" >/dev/null 2>&1 || return 1; done
    helm template dev1 "$c" -f "$lv" --set-string "$v=2Ti" >/dev/null 2>&1 || return 1
  done
  ! helm template dev1 "$c" -f "$lv" --set disk.storageClass=null >/dev/null 2>&1 || return 1
  ! helm template dev1 "$c" -f "$lv" --set-string disk.storageClass=Bad_Name >/dev/null 2>&1 || return 1
  ! helm template dev1 "$c" -f "$lv" --set disk.unknown=1Gi >/dev/null 2>&1 || return 1
}
if command -v helm >/dev/null; then
  disk_chart_ok "$DIR/charts/rex-developer" || fail "the developer chart does not size the guest's disk with ephemeral-storage, back /cache and /var/lib/docker with volumes of their own, keep the other folders on the guest's disk, or accepts a bad size"
  for e in 'templates/sandbox.yaml|s/, ephemeral-storage: {{ .Values.disk.size }}}$/}/' 'templates/sandbox.yaml|s/requests: {storage: {{ .Values.disk.cache }}}/requests: {storage: {{ .Values.disk.docker }}}/' \
      'templates/sandbox.yaml|s/requests: {storage: {{ .Values.disk.docker }}}/requests: {storage: {{ .Values.disk.cache }}}/' \
      'templates/sandbox.yaml|s/^        - name: cache$/        - {name: cache, emptyDir: {}}\n        - name: cache-unused/' 'templates/sandbox.yaml|s/{name: tmp, emptyDir: {}}/{name: tmp, emptyDir: {sizeLimit: 1Gi}}/' \
      'templates/sandbox.yaml|s/storageClassName: {{ .Values.disk.storageClass | quote }}/storageClassName: ""/' \
      'values.yaml|s/^  size: 10Gi$/  size: 5Gi/' 'values.yaml|s/^  cache: 20Gi$/  cache: 10Gi/' 'values.yaml|s/^  docker: 40Gi$/  docker: 30Gi/' \
      'values.schema.json|s/\^\[1-9\]\[0-9\]\*(Gi|Ti)\$/^[0-9]+(Gi|G|Ti)$/' 'values.schema.json|/"disk": {/,/"properties"/s/"additionalProperties": false/"additionalProperties": true/' \
      'values.schema.json|s/"required": \["storageClass"\],//' \
      'values.schema.json|s/\^\[a-z0-9\](\[a-z0-9.-\]{0,251}\[a-z0-9\])?\$/^[A-Za-z0-9_]*$/'; do
    m="$(chart_copy "${e%%|*}" "${e#*|}")" || { fail "disk mutant $e is stale"; continue; }
    ! disk_chart_ok "$m" || fail "disk mutant not caught: $e"
  done
fi
# the defaults agree in values.yaml, common.sh and .env.example
disk_defaults_ok() {  # disk_defaults_ok <values.yaml> <common.sh> <.env.example>
  local k
  for k in size:POD_DISK cache:POD_CACHE_DISK docker:POD_DOCKER_DISK; do
    local v c e
    v="$(sed -n "/^disk:/,/^$/s/^  ${k%%:*}: \(.*\)$/\1/p" "$1")"
    c="$(sed -n "s/.*\${${k#*:}:=\([^}]*\)}.*/\1/p" "$2")"
    e="$(sed -n "s/^${k#*:}=\(.*\)$/\1/p" "$3")"
    [[ -n "$v" && "$v" == "$c" && "$v" == "$e" ]] || return 1
  done
}
disk_defaults_ok "$DIR/charts/rex-developer/values.yaml" "$DIR/scripts/common.sh" "$DIR/.env.example" || fail "the disk defaults differ between values.yaml, common.sh and .env.example"
for e in 's/^POD_CACHE_DISK=20Gi$/POD_CACHE_DISK=21Gi/' 's/^POD_DOCKER_DISK=40Gi$/POD_DOCKER_DISK=41Gi/' 's/^POD_DISK=10Gi$/POD_DISK=11Gi/'; do
  m="$(mutate "$DIR/.env.example" "$e")" || { fail "disk default mutant $e is stale"; continue; }
  ! disk_defaults_ok "$DIR/charts/rex-developer/values.yaml" "$DIR/scripts/common.sh" "$m" || fail "disk default mutant not caught: $e"
done
# common.sh: a bad size stops load_env before anything is created, the good ones pass, and the sizes reach the chart's values
place_common() {  # place_common <file>: a copy of common.sh where its folder arithmetic works; prints the path
  local d="$scratch/pc.$RANDOM"; mkdir -p "$d/a/rex/scripts"; cp "$1" "$d/a/rex/scripts/common.sh"; echo "$d/a/rex/scripts/common.sh"
}
disk_env_ok() {  # disk_env_ok <common.sh>
  local cs bad v
  cs="$(place_common "$1")"
  for v in POD_DISK POD_CACHE_DISK POD_DOCKER_DISK; do
    for bad in 40GB 1.5Gi 0Gi 10 -1Gi; do
      out="$(env "$v=$bad" bash -c 'set -euo pipefail; source "$1"; load_env' _ "$cs" 2>&1)" && return 1
      grep -q "$v '$bad' is not a size in whole Gi or Ti" <<<"$out" || return 1
    done
    env "$v=2Ti" bash -c 'set -euo pipefail; source "$1"; load_env' _ "$cs" >/dev/null 2>&1 || return 1
  done
  bash -c 'set -euo pipefail; source "$1"; load_env' _ "$cs" >/dev/null 2>&1 || return 1
  grep -q 'disk: {size: \$dsk, cache: \$cdsk, docker: \$ddsk, storageClass: \$sc}' "$1" &&
    grep -q -- '--arg dsk "\$POD_DISK" --arg cdsk "\$POD_CACHE_DISK" --arg ddsk "\$POD_DOCKER_DISK" --arg sc "\$sc"' "$1"
}
disk_env_ok "$DIR/scripts/common.sh" || fail "common.sh does not refuse a bad POD_DISK, POD_CACHE_DISK or POD_DOCKER_DISK, or does not pass the sizes to the chart"
for e in 's/\^\[1-9\]\[0-9\]\*(Gi|Ti)\$/^[0-9]+(Gi|Ti|GB)$/' 's/for disk in POD_DISK POD_CACHE_DISK POD_DOCKER_DISK/for disk in POD_DISK POD_CACHE_DISK/' 's/for disk in POD_DISK POD_CACHE_DISK POD_DOCKER_DISK/for disk in POD_CACHE_DISK POD_DOCKER_DISK/' \
    's/cache: \$cdsk, docker: \$ddsk/cache: $ddsk, docker: $cdsk/' 's/size: \$dsk, cache/size: $cdsk, cache/'; do
  m="$(mutate "$DIR/scripts/common.sh" "$e")" || { fail "disk size mutant $e is stale"; continue; }
  ! disk_env_ok "$m" || fail "disk size mutant not caught: $e"
done
# The StorageClass choice, with kc stubbed: one fitting default is used and nothing is created; otherwise the blueprint's own class,
# created once when absent, reused when it carries its label, refused when it does not; STORAGE_CLASS must fit.
sc_fit='{"metadata":{"name":"auto-ebs-sc","annotations":{"storageclass.kubernetes.io/is-default-class":"true"}},"provisioner":"ebs.csi.eks.amazonaws.com","reclaimPolicy":"Delete","volumeBindingMode":"WaitForFirstConsumer","parameters":{"type":"gp3","encrypted":"true","tagSpecification_1":"ManagedBy=rex","tagSpecification_2":"auto-delete=no"}}'
sc_extra=auto-delete=no
sc_run() {  # sc_run <common.sh> <jq edit of the fitting class> [extra items json] [STORAGE_CLASS]: prints "<chosen> <creates>"; fails when it stopped
  local cs items
  cs="$(place_common "$1")"
  items="[$(jq -c "$2" <<<"$sc_fit")${3:+,$3}]"
  printf '{"items":%s}\n' "$items" >"$scratch/sc.json"; : >"$scratch/sc.created"
  rm -f "$scratch/sc.manifest"
  ( source "$cs"; STATE_FILE="$scratch/sc.state"; : >"$STATE_FILE"; STORAGE_CLASS="${4:-}"; KUBE_CONTEXT=stub
    EXTRA_TAGS="$sc_extra"; build_tags; SAMPLE_DIR="$DIR"   # the tags of the run; sc_extra is set by the caller
    kc() { if [[ "$1 $2 $3" == "get storageclass -o" ]]; then cat "$scratch/sc.json"; elif [[ "$1" == create ]]; then echo created >>"$scratch/sc.created"; cat >"$scratch/sc.manifest"; else return 1; fi; }
    choose_storage_class >/dev/null 2>"$scratch/sc.err" || exit 1
    echo "$(state_get STORAGE_CLASS) $(grep -c created "$scratch/sc.created" || true)" )
}
sc_own='{"metadata":{"name":"rex-gp3","labels":{"app.kubernetes.io/managed-by":"rex"}},"provisioner":"ebs.csi.eks.amazonaws.com","reclaimPolicy":"Delete","volumeBindingMode":"WaitForFirstConsumer","parameters":{"type":"gp3","encrypted":"true","tagSpecification_1":"ManagedBy=rex","tagSpecification_2":"auto-delete=no"}}'
sc_ok() {  # sc_ok <common.sh>
  [[ "$(sc_run "$1" '.')" == "auto-ebs-sc 0" ]] || return 1
  for edit in '.reclaimPolicy="Retain"' '.volumeBindingMode="Immediate"' '.parameters.type="io2"' '.parameters.encrypted="false"' 'del(.parameters.encrypted)' \
      '.provisioner="ebs.csi.aws.com"' 'del(.metadata.annotations)'; do
    [[ "$(sc_run "$1" "$edit")" == "rex-gp3 1" ]] || return 1               # nothing fits: the blueprint's own class, created once
  done
  [[ "$(sc_run "$1" '.parameters.type=null | del(.parameters.type)')" == "auto-ebs-sc 0" ]] || return 1    # no type means gp3
  [[ "$(sc_run "$1" '.' "$(jq -c '.metadata.name="other-sc"' <<<"$sc_fit")")" == "rex-gp3 1" ]] || return 1   # two fitting defaults: not guessed
  [[ "$(sc_run "$1" '.reclaimPolicy="Retain"' "$sc_own")" == "rex-gp3 0" ]] || return 1                    # own class present and marked: reused
  sc_run "$1" '.reclaimPolicy="Retain"' "$(jq -c '.metadata.labels={}' <<<"$sc_own")" >/dev/null && return 1   # present, not ours: stop
  sc_run "$1" '.reclaimPolicy="Retain"' "$(jq -c '.reclaimPolicy="Retain"' <<<"$sc_own")" >/dev/null && return 1   # ours but drifted: stop, never changed
  sc_run "$1" '.reclaimPolicy="Retain"' "$(jq -c '.parameters.encrypted="false"' <<<"$sc_own")" >/dev/null && return 1
  sc_run "$1" '.' '' my-class >/dev/null && return 1                                                      # named by the reader, absent
  [[ "$(sc_run "$1" 'del(.metadata.annotations)' '' auto-ebs-sc)" == "auto-ebs-sc 0" ]] || return 1       # named by the reader, fits
  sc_run "$1" '.reclaimPolicy="Retain"' '' auto-ebs-sc >/dev/null && return 1                                # named by the reader, does not fit
  # The tags: a class counts as a fit only when it carries ManagedBy=rex and every EXTRA_TAGS pair (more is fine for a default class).
  for edit in 'del(.parameters.tagSpecification_2)' 'del(.parameters.tagSpecification_1)' '.parameters.tagSpecification_2="auto-delete=yes"' \
      '.parameters.tagSpecification_1="ManagedBy=other"'; do
    [[ "$(sc_run "$1" "$edit")" == "rex-gp3 1" ]] || return 1               # a default class without the tags: the blueprint's own class
  done
  [[ "$(sc_run "$1" '.parameters.tagSpecification_3="x=y"')" == "auto-ebs-sc 0" ]] || return 1                  # more tags than needed still fits
  # the blueprint's own class must carry exactly the tags: fewer or more is refused, and the message says how to go on
  sc_run "$1" '.reclaimPolicy="Retain"' "$(jq -c '.parameters.tagSpecification_3="x=y"' <<<"$sc_own")" >/dev/null && return 1
  sc_run "$1" '.reclaimPolicy="Retain"' "$(jq -c 'del(.parameters.tagSpecification_2)' <<<"$sc_own")" >/dev/null && return 1
  grep -qF 'delete storageclass rex-gp3' "$scratch/sc.err" || return 1
  # named by the reader and lacking a tag: refused, and the message says which
  sc_run "$1" 'del(.parameters.tagSpecification_2)' '' auto-ebs-sc >/dev/null && return 1
  grep -qF 'auto-delete=no' "$scratch/sc.err" || return 1
  [[ "$(sc_run "$1" '.' '' auto-ebs-sc)" == "auto-ebs-sc 0" ]] || return 1
  # The created class carries ManagedBy=rex as tagSpecification_1 and each pair after it, in order.
  [[ "$(sc_run "$1" 'del(.metadata.annotations)')" == "rex-gp3 1" ]] || return 1
  grep -qF 'tagSpecification_1: "ManagedBy=rex"' "$scratch/sc.manifest" && grep -qF 'tagSpecification_2: "auto-delete=no"' "$scratch/sc.manifest" &&
    ! grep -q 'tagSpecification_3\|EXTRA_TAG_SPECS' "$scratch/sc.manifest" || return 1
  sc_extra="owner=team-a,cost-center=42"
  [[ "$(sc_run "$1" '.')" == "rex-gp3 1" ]] || { sc_extra=auto-delete=no; return 1; }                           # the default class lacks them
  grep -qF 'tagSpecification_2: "owner=team-a"' "$scratch/sc.manifest" && grep -qF 'tagSpecification_3: "cost-center=42"' "$scratch/sc.manifest" &&
    ! grep -q 'auto-delete' "$scratch/sc.manifest" || { sc_extra=auto-delete=no; return 1; }
  [[ "$(sc_run "$1" '.parameters.tagSpecification_2="owner=team-a" | .parameters.tagSpecification_3="cost-center=42"')" == "auto-ebs-sc 0" ]] || { sc_extra=auto-delete=no; return 1; }
  sc_extra=""                                                                                                   # no extra tags: ManagedBy=rex alone
  [[ "$(sc_run "$1" 'del(.parameters.tagSpecification_2)')" == "auto-ebs-sc 0" ]] || { sc_extra=auto-delete=no; return 1; }
  [[ "$(sc_run "$1" 'del(.metadata.annotations)')" == "rex-gp3 1" ]] && ! grep -q 'tagSpecification_2' "$scratch/sc.manifest" || { sc_extra=auto-delete=no; return 1; }
  sc_extra=auto-delete=no
  return 0
}
sc_ok "$DIR/scripts/common.sh" || fail "common.sh does not choose the StorageClass as documented (the one fitting default, else its own class, created once and only when marked)"
for e in 's/ and .reclaimPolicy=="Delete"//' 's/ and .volumeBindingMode=="WaitForFirstConsumer"//' 's/ and (.parameters.encrypted=="true")//;s/\.volumeBindingMode=="WaitForFirstConsumer")/.volumeBindingMode=="WaitForFirstConsumer")/' \
    's/ and ((.parameters.type \/\/ "gp3")=="gp3")//' 's/\[\[ "\$n" != 1 \]\]/[[ "$n" -lt 1 ]]/' 's/ == "\$SAMPLE" \]\] ||$/ != "" ]] ||/' 's/kc create -f/kc get -f/' 's/^          die "storageclass\/$pick is marked.*$/          true/' \
    's/all(\$req\[\]; \. as \$r | any(\$t\[\]; \. == \$r))/true/' 's/ and (if \$exact then (\$t | sort) == (\$req | sort) else true end)//' \
    's/\[\[ -z "\$missing" \]\] || die/true || die/' 's/for p in "\${TAG_PAIRS\[@\]:1}"/for p in/' 's/local line i=2 p/local line i=3 p/' \
    's/\^tagSpecification_\[0-9\]+\$/^tagSpecification_1$/'; do
  m="$(mutate "$DIR/scripts/common.sh" "$e")" || { fail "StorageClass mutant $e is stale"; continue; }
  ! sc_ok "$m" || fail "StorageClass mutant not caught: $e"
done
# the scripts that use it: setup chooses it, clean removes only a marked own class and says so when it cannot read it, the class is not a
# default and carries the label and the tags of its volumes
sc_files_ok() {  # sc_files_ok <setup.sh> <clean.sh> <storage-class.yaml>
  grep -q '^choose_storage_class$' "$1" || return 1
  ! grep -q 'is-default-class' "$3" || return 1
  grep -q 'managed-by: rex' "$3" && grep -q 'tagSpecification_1: "ManagedBy=rex"' "$3" && grep -q '# <EXTRA_TAG_SPECS>' "$3" && ! grep -q 'auto-delete' "$3" || return 1
  grep -q 'elif \[\[ "\$sc_mark" == "\$SAMPLE" \]\]; then kc delete storageclass "\$OWN_STORAGE_CLASS"' "$2" || return 1
  grep -q 'could not read it)"; rc=1; sc_mark=SKIP' "$2" || return 1
  grep -q 'elif \[\[ "\$sc_mark" != SKIP \]\]; then skip "storageclass \$OWN_STORAGE_CLASS is not marked' "$2"
}
sc_files_ok "$DIR/scripts/setup.sh" "$DIR/scripts/clean.sh" "$DIR/deploy/storage-class.yaml" || fail "setup.sh, clean.sh or deploy/storage-class.yaml do not choose, mark and remove the blueprint's StorageClass as documented"
m="$(mutate "$DIR/scripts/setup.sh" '/^choose_storage_class$/d')" && { ! sc_files_ok "$m" "$DIR/scripts/clean.sh" "$DIR/deploy/storage-class.yaml" || fail "setup.sh StorageClass mutant not caught"; }
for e in 's/\[\[ "\$sc_mark" == "\$SAMPLE" \]\]; then kc delete/[[ -n "$sc_mark" ]]; then kc delete/' 's/ sc_mark=SKIP; }/ }/' 's/elif \[\[ "\$sc_mark" != SKIP \]\]; then skip/elif false; then skip/'; do
  m="$(mutate "$DIR/scripts/clean.sh" "$e")" || { fail "clean.sh StorageClass mutant $e is stale"; continue; }
  ! sc_files_ok "$DIR/scripts/setup.sh" "$m" "$DIR/deploy/storage-class.yaml" || fail "clean.sh StorageClass mutant not caught: $e"
done
for e in '/EXTRA_TAG_SPECS/d' 's/EXTRA_TAG_SPECS/EXTRA/' '/tagSpecification_1/d' '$a  tagSpecification_2: "auto-delete=no"' '/managed-by: rex/d' 's/^provisioner:/  annotations: {storageclass.kubernetes.io\/is-default-class: "true"}\nprovisioner:/'; do
  m="$(mutate "$DIR/deploy/storage-class.yaml" "$e")" || { fail "storage-class.yaml mutant $e is stale"; continue; }
  ! sc_files_ok "$DIR/scripts/setup.sh" "$DIR/scripts/clean.sh" "$m" || fail "storage-class.yaml mutant not caught: $e"
done
[[ $rc == 0 ]] && echo "OK: pod disks: guest disk sized by ephemeral-storage, /cache and /var/lib/docker on volumes of their own, sizes validated as whole Gi or Ti, defaults agree, StorageClass chosen and never changed"

# 17. The AWS and EKS IaC tools: the 21 entries in mise.toml are each pinned to one version (aws-cli from the aqua backend, the
# v2 line, not the PyPI v1 package; the three Python tools from PyPI), tfenv is not installed (mise pins terraform), dig and
# nslookup come from bind9-dnsutils, and the image build prints the versions of kubectl, helm and terraform and stops when
# the AWS CLI is not v2. Each condition also runs on a copy with one mistake put in, which must fail.
iac_keys=(kubectl helm kustomize kubectx kubens kubelogin k9s kubebuilder argocd flux2 eksctl aws-iam-authenticator '"aqua:aws/aws-cli"' '"aqua:aws/aws-sam-cli"' terraform tflint terraform-docs pre-commit '"pypi:cfn-lint"' '"pypi:cloudformation-cli"' '"pypi:checkov"')
iac_ok() {  # iac_ok <Dockerfile> <mise.toml>
  local k
  for k in "${iac_keys[@]}"; do grep -qE "^$k = \"[0-9]+\.[0-9]+\.[0-9]+\"( |$)" "$2" || return 1; done
  [[ "$(grep -cE '^(kubectl|helm|kustomize|kubectx|kubens|kubelogin|k9s|kubebuilder|argocd|flux2|eksctl|aws-iam-authenticator|terraform|tflint|terraform-docs|pre-commit|"aqua:aws/aws-cli"|"aqua:aws/aws-sam-cli"|"pypi:cfn-lint"|"pypi:cloudformation-cli"|"pypi:checkov") = ' "$2")" == 21 ]] &&
  ! sed 's/#.*//' "$2" | grep -qi 'tfenv\|awscli' &&
  grep -qE ' sudo bind9-dnsutils; \\$' "$1" &&
  grep -qF "v=\"\$(aws --version)\"; grep -q '^aws-cli/2' <<<\"\$v\"" "$1" && grep -qF 'kubectl version --client; helm version --short; terraform version;' "$1"
}
iac_ok "$df" "$ml" || fail "mise.toml does not pin the 21 AWS and EKS IaC tools (one version each, AWS CLI v2 from aqua), or the Dockerfile lacks bind9-dnsutils or the AWS CLI v2 check"
for k in "${iac_keys[@]}"; do
  m="$(mutate "$ml" "\\#^$k = #d")" && { ! iac_ok "$df" "$m" || fail "iac mutant not caught: $k removed from mise.toml"; }
  m="$(mutate "$ml" "s#^$k = \"[0-9.]*\"#$k = \"latest\"#")" && { ! iac_ok "$df" "$m" || fail "iac mutant not caught: $k not pinned"; }
done
m="$(mutate "$ml" 's/^"aqua:aws\/aws-cli"/"pypi:awscli"/')" && { ! iac_ok "$df" "$m" || fail "iac mutant not caught: AWS CLI from PyPI"; }
m="$(mutate "$ml" 's#^kubectl = "\([0-9.]*\)"#kubectl = "\1latest"#')" && { ! iac_ok "$df" "$m" || fail "iac mutant not caught: a suffix after the version"; }
m="$(mutate "$ml" 's/^terraform = /tfenv = /')" && { ! iac_ok "$df" "$m" || fail "iac mutant not caught: tfenv instead of terraform"; }
for e in 's# sudo bind9-dnsutils; # sudo; #' "s#grep -q '^aws-cli/2' <<<\"\$v\"#true#" 's#kubectl version --client; ##'; do
  m="$(mutate "$df" "$e")" || { fail "iac mutant $e is stale"; continue; }
  ! iac_ok "$m" "$ml" || fail "iac mutant not caught: $e"
done
[[ $rc == 0 ]] && echo "OK: AWS and EKS IaC tools: 21 pinned mise entries, AWS CLI v2, no tfenv, dig and nslookup from bind9-dnsutils"

# 23. No early-closing pipe in the image build. The Dockerfile runs under pipefail, and `cmd | grep -q` (or `| head`) makes the
# reader exit while cmd can still be writing: cmd dies of SIGPIPE and the step fails with exit 141, on a busy builder only (rex,
# pipx and aws each had this form; 2 of 5 builds failed). The three version checks capture the output first and test a here-string.
# Each condition also runs on a copy with the pipe put back, which must fail.
pipe_ok() {  # pipe_ok <Dockerfile>
  ! grep -qE '\|[[:space:]]*(grep[^|;&]*[[:space:]]-[A-Za-z]*q|grep[^|;&]*--quiet|head([][:space:];&|)]|$))' "$1" &&
  grep -qF 'v="$(rex version)"; grep -qx "rex ${REX_VERSION}" <<<"$v"' "$1" &&
  grep -qF 'v="$(pipx --version)"; grep -qx "$PIPX_VERSION" <<<"$v"' "$1" &&
  grep -qF "v=\"\$(aws --version)\"; grep -q '^aws-cli/2' <<<\"\$v\"" "$1"
}
pipe_ok "$df" || fail "the image build pipes a command into grep -q or head (SIGPIPE under pipefail), or a version check does not capture its output first"
for e in 's#v="\$(rex version)"; grep -qx "rex \${REX_VERSION}" <<<"\$v"#rex version | grep -qx "rex ${REX_VERSION}"#' \
    's#v="\$(pipx --version)"; grep -qx "\$PIPX_VERSION" <<<"\$v"#pipx --version | grep -qx "$PIPX_VERSION"#' \
    "s#v=\"\$(aws --version)\"; grep -q '^aws-cli/2' <<<\"\$v\"#aws --version | grep -q '^aws-cli/2'#" \
    's#; kiro-cli --version$#; kiro-cli --version | head -1#' 's#; kiro-cli --version$#; kiro-cli --version | head -1; true#' \
    's#; kiro-cli --version$#; kiro-cli --version | grep -qE kiro#' 's#; kiro-cli --version$#; kiro-cli --version | grep -qi kiro#' \
    's#; kiro-cli --version$#; kiro-cli --version | grep -q kiro#' \
    's#; kiro-cli --version$#; kiro-cli --version | grep --quiet kiro#'; do
  m="$(mutate "$df" "$e")" || { fail "pipe mutant $e is stale"; continue; }
  ! pipe_ok "$m" || fail "pipe mutant not caught: $e"
done
[[ $rc == 0 ]] && echo "OK: no version check pipes into grep -q or head in the image build (rex, pipx and aws capture the output first)"

# 24. The image build reuses its cache and ships no shared key. Each ARG (all but TARGETARCH) sits right above the instruction that
# reads it, so a changed default reruns that step and the ones below it. The steps that change least come first: apt, Docker, user,
# mise, terminal-browser, then mise.toml and the three mise installs, then pipx, Playwright and agent-browser, then Kiro CLI, Rex and
# the Rex config check (bumped most often, cheap to repeat), and the apt-mark baseline after the last apt install. Measured: a Rex
# bump placed above `mise install` reran it (125 s); placed last it reruns only itself and the small steps after it (5 s). The mise
# tools install in exactly three steps with the stated tools, each clearing /cache once. Every curl retries, the Docker key check does
# not pipe gpg into an awk that exits, the sshd host keys the package made are removed in the apt step and nothing makes them again,
# and nothing needs the locales package or the Java jmods. Each condition also runs on a copy with one mistake put in, which must fail.
curl_retry='--retry 5 --retry-all-errors --retry-delay 2'
dockerfile_instrs() {  # dockerfile_instrs <Dockerfile>: one instruction per line, continuation lines joined, comments and blank lines dropped
  awk '
    function flush() { if (ins != "") print ins; ins = "" }
    /^[[:space:]]*#/ || /^[[:space:]]*$/ { next }
    { l = $0; c = (l ~ /\\$/); sub(/[[:space:]]*\\$/, "", l); gsub(/[[:space:]]+/, " ", l); sub(/^ /, "", l); if (!cont) { flush(); ins = l } else ins = ins " " l; cont = c }
    END { flush() }' "$1"
}
opt_ok() {  # opt_ok <Dockerfile>
  local f="$1" n prev=0 s k ins mise_n=0 g1='' g2='' g3='' apt_n=0
  # ARG placement: the first instruction after an ARG (any kind) must read every ARG declared since the last instruction.
  dockerfile_instrs "$f" | awk '
    /^ARG [A-Za-z0-9_]+(=| |$)/ { n=$2; sub(/=.*/, "", n); if (n != "TARGETARCH") pend[n]=1; next }
    { for (n in pend) if ($0 !~ ("[$][{]?" n "([^A-Za-z0-9_]|$)")) bad=1; delete pend }
    END { for (n in pend) bad=1; exit bad }' || return 1
  # Order of the steps.
  for s in 'rm -f /etc/ssh/ssh_host_*' 'docker buildx version' 'visudo -c' 'mise --version' \
      'terminal-browser --version' 'COPY mise.toml' 'ln -s "$(mise which omp)"' 'pipx --version' 'playwright install --with-deps' \
      'npm install --prefix /opt/agent-browser' 'kiro-cli --version' 'grep -qx "rex ${REX_VERSION}"' '! grep -qi warning' 'apt-mark showmanual'; do
    n="$(dockerfile_instrs "$f" | grep -nF -- "$s" | head -1 | cut -d: -f1)"; [[ -n "$n" && "$n" -gt "$prev" ]] || return 1; prev="$n"
  done
  # Exactly three mise installs, in order: the languages, the coding CLIs, then the rest with the checks; each clears /cache once.
  while IFS= read -r ins; do
    [[ "$ins" == RUN\ * && "$ins" == *'mise install'* ]] || continue
    mise_n=$((mise_n + 1))
    [[ "$(grep -o 'rm -rf /cache/\* /root/.cache' <<<"$ins" | wc -l)" == 1 ]] || return 1
    case "$mise_n" in 1) g1="$ins" ;; 2) g2="$ins" ;; 3) g3="$ins" ;; esac
  done < <(dockerfile_instrs "$f")
  [[ "$mise_n" == 3 && "$(dockerfile_instrs "$f" | grep '^RUN ' | grep -o 'mise install' | wc -l)" == 3 ]] || return 1
  for k in go python uv java maven gradle rust node bun pnpm '"npm:yarn"' '"npm:playwright"'; do
    [[ "$g1" == *"mise install"*" $k"* ]] || return 1
  done
  [[ "$g1" == *'mise install go python uv java maven gradle rust node bun pnpm "npm:yarn" "npm:playwright";'* ]] || return 1
  [[ "$g2" == *'mise install claude codex opencode pi "github:can1357/oh-my-pi";'* ]] || return 1
  [[ "$g3" == *'mise install; test -z "$(mise ls --missing)"'* ]] || return 1
  # Retries on every download, no early-closing awk, nothing for locales or jmods.
  [[ "$(grep -c 'curl -' <(grep -v '^#' "$f"))" == "$(grep -c "curl -fsSL $curl_retry " "$f")" && "$(grep -c "curl -fsSL $curl_retry " "$f")" == 6 ]] || return 1
  ! grep -qE '\|[[:space:]]*awk[^|]*exit' "$f" && grep -qF 'k="$(gpg --show-keys --with-colons /tmp/docker.asc)"' "$f" || return 1
  ! grep -qE 'locales|locale-gen' <(dockerfile_instrs "$f") && [[ "$(dockerfile_instrs "$f" | grep -cE 'jmods|src[.]zip')" == 1 ]] && grep -qF 'rm -rf "$j/jmods" "$j/lib/src.zip"' "$f" || return 1
  # The host keys: removed inside the one instruction that installs openssh-server, after the install, and nothing later makes keys.
  while IFS= read -r ins; do
    if [[ "$ins" == *openssh-server* ]]; then
      apt_n=$((apt_n + 1))
      [[ "$ins" == *'apt-get install'*'openssh-server'*'; rm -f /etc/ssh/ssh_host_*;'* ]] || return 1
    elif [[ "$apt_n" -gt 0 ]] && grep -qE 'ssh-keygen|ssh_host_|dpkg-reconfigure' <<<"$ins"; then
      return 1
    fi
  done < <(dockerfile_instrs "$f")
  [[ "$apt_n" == 1 ]]
}
opt_ok "$df" || fail "the image build declares an ARG away from the instruction that reads it, runs its steps out of order, installs mise tools in other than three steps, lacks a curl retry, pipes gpg into awk exit, keeps or remakes the sshd host keys, or still ships locales or the Java jmods"
for e in '/^ARG TARGETARCH=amd64/a ARG UNUSED_X=1' '/^ARG PIPX_VERSION=/d;/^ARG TARGETARCH=amd64/a ARG PIPX_VERSION=1.21.5' \
    '/^ARG REX_COMMIT=/d;/^ARG TARGETARCH=amd64/a ARG REX_COMMIT=x' '/^ARG BUN_SHA256_AMD64=/d;/^ARG TARGETARCH=amd64/a ARG BUN_SHA256_AMD64=x' \
    's#^ARG MISE_VERSION=.*#&\nARG KIRO_X=1#' 's#^ARG DOCKER_VERSION=.*#ARG DOCKER_X=1\n&#' \
    's#^ARG TB_VERSION=.*#&\nARG ENV_X=1\nENV ENV_Y=2#' 's#^ARG PIPX_VERSION=.*#&\nCOPY mise.toml /etc/mise/other.toml#' \
    's# '"$curl_retry"'##' 's# --retry-all-errors##' 's# --retry 5 # #' \
    "s# $curl_retry -o /tmp/rex.tgz# -o /tmp/rex.tgz#" "s# $curl_retry -o /tmp/kiro.tgz# -o /tmp/kiro.tgz#" "s# $curl_retry -o /tmp/tb.tgz# -o /tmp/tb.tgz#" \
    "s# $curl_retry -o /usr/local/bin/mise# -o /usr/local/bin/mise#" "s# $curl_retry -o /usr/local/bin/pipx# -o /usr/local/bin/pipx#" \
    "s# $curl_retry https://download.docker.com# https://download.docker.com#" \
    '/^    rm -f \/etc\/ssh\/ssh_host_\*; \\$/d' 's#rm -f /etc/ssh/ssh_host_\*; #true; #' \
    's#^RUN apt-mark showmanual.*#&\nRUN rm -f /etc/ssh/ssh_host_*#' 's#^RUN apt-mark showmanual.*#&\nRUN ssh-keygen -A#' \
    's#test "\$(awk -F: #test "$(gpg --show-keys --with-colons /tmp/docker.asc | awk -F: #' 's#^    k="\$(gpg --show-keys --with-colons /tmp/docker.asc)"; \\#    true; \\#' \
    's# tmux sudo # tmux locales sudo #' 's#rm -rf "\$j/jmods" "\$j/lib/src.zip"#true#' \
    '/^COPY mise.toml /d;/^ARG TARGETARCH=amd64/a COPY mise.toml /etc/mise/config.toml' '/^RUN apt-mark showmanual/d;/^ARG TARGETARCH=amd64/a RUN apt-mark showmanual | sort >/opt/rex/apt-manual-baseline.txt' \
    's#^RUN apt-mark showmanual.*#&\nCOPY ssh_host_rsa_key /etc/ssh/ssh_host_rsa_key#' 's#^RUN apt-mark showmanual.*#&\nRUN mkdir /opt/mise/installs/java/x/jmods#' \
    '/^ARG PIPX_VERSION=/d;/^ARG TARGETARCH=amd64/a ARG PIPX_VERSION' \
    's#^RUN apt-mark showmanual.*#\# apt-mark showmanual\nRUN true#' \
    '0,/^    rm -rf \/cache\/\* \/root\/.cache$/s##    true#' 's#^RUN mise install; \\#RUN mise install go; \\#' \
    's#^RUN mise install claude codex opencode pi "github:can1357/oh-my-pi"; \\#RUN mise install claude codex opencode pi; \\#' \
    's# "npm:playwright"; \\# ; \\#' 's#^    mise install go python#    mise install python#' \
    's#^RUN mise install; \\#RUN mise install; mise install; \\#' 's#^RUN mise install; \\#RUN mise install gh; \\#'; do
  m="$(mutate "$df" "$e")" || { fail "image build mutant $e is stale"; continue; }
  ! opt_ok "$m" || fail "image build mutant not caught: $e"
done
[[ $rc == 0 ]] && echo "OK: image build cache and keys: each ARG beside the instruction that reads it, steps in order, mise installed in three steps, curl retries, no gpg-into-awk pipe, no baked or remade sshd host keys, no locales package or Java jmods"

# 25. The pod's /dev/shm. It is an in-memory emptyDir whose size is the chart value pod.shm (2Gi by default, POD_SHM in .env), so the
# admin sets it without editing the chart. The value is a whole number of Mi or Gi in the chart's schema and in common.sh, the
# defaults agree in values.yaml, common.sh and .env.example, and common.sh refuses a size that is not smaller than POD_MEMORY (the
# memory it is counted in), comparing the two in Mi. Each condition also runs on a copy with one mistake put in, which must fail.
shm_chart_ok() {  # shm_chart_ok <chart folder>
  local c="$1" lv="$1/ci/lint-values.yaml" out bad
  out="$(helm template dev1 "$c" -f "$lv" 2>&1)" || return 1
  [[ "$(grep -c 'sizeLimit: 2Gi' <<<"$out")" == 1 && "$(grep -c 'sizeLimit' <<<"$out")" == 1 ]] || return 1
  out="$(helm template dev1 "$c" -f "$lv" --set-string pod.shm=4Gi 2>&1)" || return 1
  grep -q '{name: shm, emptyDir: {medium: Memory, sizeLimit: 4Gi}}' <<<"$out" && ! grep -q 'sizeLimit: 2Gi' <<<"$out" || return 1
  helm template dev1 "$c" -f "$lv" --set-string pod.shm=512Mi >/dev/null 2>&1 || return 1
  helm template dev1 "$c" -f "$lv" --set-string pod.shm=9999999Gi >/dev/null 2>&1 || return 1
  ! helm template dev1 "$c" -f "$lv" --set pod.shm=null >/dev/null 2>&1 || return 1       # the key may not be deleted: the volume would have no size limit
  for bad in 0Gi 1.5Gi 2G 2 -1Gi 02Gi 512MB 2Gix "2Gi " 2Ki 2Ti 99999999Gi Gi ""; do ! helm template dev1 "$c" -f "$lv" --set-string "pod.shm=$bad" >/dev/null 2>&1 || return 1; done
}
shm_defaults_ok() {  # shm_defaults_ok <values.yaml> <common.sh> <.env.example>
  local v c e
  v="$(sed -n '/^pod:/,/^$/s/^  shm: \(.*\)$/\1/p' "$1")"
  c="$(sed -n 's/.*\${POD_SHM:=\([^}]*\)}.*/\1/p' "$2")"
  e="$(sed -n 's/^POD_SHM=\(.*\)$/\1/p' "$3")"
  [[ -n "$v" && "$v" == "$c" && "$v" == "$e" ]]
}
shm_env_ok() {  # shm_env_ok <common.sh>
  local cs bad out
  cs="$(place_common "$1")"
  for bad in 0Gi 1.5Gi 2G 2 -1Gi 02Gi 512MB 2Gix "2Gi " 2Ki 2Ti 99999999Gi 9999999999999999Gi; do
    out="$(env "POD_SHM=$bad" bash -c 'set -euo pipefail; source "$1"; load_env' _ "$cs" 2>&1)" && return 1
    grep -q "POD_SHM '$bad' is not a size in whole Mi or Gi" <<<"$out" || return 1
  done
  # more than half of POD_MEMORY: half plus one Mi, equal, bigger, and the same sizes written in the other unit
  for bad in "8Gi 8Gi" "9Gi 8Gi" "7Gi 8Gi" "4097Mi 8Gi" "4Gi 4096Mi" "3Gi 4096Mi" "4096Mi 4Gi" "5Gi 08Gi" "9999999Gi 8Gi"; do
    out="$(env "POD_SHM=${bad% *}" "POD_MEMORY=${bad#* }" bash -c 'set -euo pipefail; source "$1"; load_env' _ "$cs" 2>&1)" && return 1
    grep -q "is more than half of POD_MEMORY" <<<"$out" || return 1
  done
  # accepted: the default, exactly half (in both units), one Mi under half, Mi units, and a leading zero in POD_MEMORY (not octal)
  for bad in "2Gi 8Gi" "4Gi 8Gi" "4096Mi 8Gi" "4095Mi 8Gi" "512Mi 4Gi" "2Gi 4Gi" "2048Mi 4Gi" "2Gi 08Gi" "4Gi 08Gi" "4999999Gi 9999999Gi"; do
    env "POD_SHM=${bad% *}" "POD_MEMORY=${bad#* }" bash -c 'set -euo pipefail; source "$1"; load_env' _ "$cs" >/dev/null 2>&1 || return 1
  done
  bash -c 'set -euo pipefail; source "$1"; load_env' _ "$cs" >/dev/null 2>&1 || return 1
  grep -q 'pod: {cpu: \$cpu, memory: \$mem, shm: \$shm}' "$1" && grep -q -- '--arg mem "\$POD_MEMORY" --arg shm "\$POD_SHM"' "$1"
}
if command -v helm >/dev/null; then
  shm_chart_ok "$DIR/charts/rex-developer" || fail "the developer chart does not size /dev/shm from pod.shm (2Gi by default), or accepts a bad size"
  for e in 'templates/sandbox.yaml|s/sizeLimit: {{ .Values.pod.shm }}/sizeLimit: 1Gi/' 'templates/sandbox.yaml|s/sizeLimit: {{ .Values.pod.shm }}/sizeLimit: {{ .Values.pod.memory }}/' \
      'values.yaml|s/^  shm: 2Gi$/  shm: 1Gi/' 'values.yaml|/^  shm: 2Gi$/d' \
      'values.schema.json|s/\^\[1-9\]\[0-9\]{0,6}(Mi|Gi)\$/^[0-9]+(Mi|Gi|MB)$/' 'values.schema.json|s/\^\[1-9\]\[0-9\]{0,6}(Mi|Gi)\$/^[0-9]*(Mi|Gi)$/' \
      'values.schema.json|s/\^\[1-9\]\[0-9\]{0,6}(Mi|Gi)\$/^[1-9][0-9]{0,6}(Mi|Gi)/' 'values.schema.json|s/\^\[1-9\]\[0-9\]{0,6}(Mi|Gi)\$/^[1-9][0-9]{0,6}(Mi|Gi|Ti)$/' \
      'values.schema.json|s/\^\[1-9\]\[0-9\]{0,6}(Mi|Gi)\$/^[1-9][0-9]*(Mi|Gi)$/' 'values.schema.json|/"pod": {/,/"properties"/s/"required": \["shm"\],//'; do
    m="$(chart_copy "${e%%|*}" "${e#*|}")" || { fail "shm mutant $e is stale"; continue; }
    ! shm_chart_ok "$m" || fail "shm mutant not caught: $e"
  done
fi
shm_defaults_ok "$DIR/charts/rex-developer/values.yaml" "$DIR/scripts/common.sh" "$DIR/.env.example" || fail "the /dev/shm default differs between values.yaml, common.sh and .env.example"
m="$(mutate "$DIR/.env.example" 's/^POD_SHM=2Gi$/POD_SHM=3Gi/')" && { ! shm_defaults_ok "$DIR/charts/rex-developer/values.yaml" "$DIR/scripts/common.sh" "$m" || fail "shm default mutant not caught: .env.example"; }
m="$(mutate "$DIR/scripts/common.sh" 's/\${POD_SHM:=2Gi}/${POD_SHM:=1Gi}/')" && { ! shm_defaults_ok "$DIR/charts/rex-developer/values.yaml" "$m" "$DIR/.env.example" || fail "shm default mutant not caught: common.sh"; }
shm_env_ok "$DIR/scripts/common.sh" || fail "common.sh does not refuse a bad POD_SHM or one over half of POD_MEMORY, accepts a good one, or does not pass it to the chart"
for e in 's/\^\[1-9\]\[0-9\]{0,6}(Mi|Gi)\$/^[0-9]+(Mi|Gi|MB)$/' 's/\^\[1-9\]\[0-9\]{0,6}(Mi|Gi)\$/^[0-9]*(Mi|Gi)$/' 's/\^\[1-9\]\[0-9\]{0,6}(Mi|Gi)\$/^[1-9][0-9]{0,6}(Mi|Gi)/' 's/\^\[1-9\]\[0-9\]{0,6}(Mi|Gi)\$/^[1-9][0-9]{0,6}(Mi|Gi|Ti)$/' \
    's/\^\[1-9\]\[0-9\]{0,6}(Mi|Gi)\$/^[1-9][0-9]*(Mi|Gi)$/' 's/^  (( \$(to_mi "\$POD_SHM") \* 2 <= /  (( 1 || $(to_mi "$POD_SHM") * 2 <= /' \
    's/to_mi "\$POD_SHM") \* 2 <= /to_mi "$POD_SHM") * 2 < /' 's/to_mi "\$POD_SHM") \* 2 <= /to_mi "$POD_SHM") * 1 <= /' 's/to_mi "\$POD_SHM") \* 2 <= /to_mi "$POD_SHM") * 3 <= /' \
    's/to_mi "\$POD_SHM") \* 2 <= /to_mi "$POD_SHM") <= /' 's/ \* 1024))/))/' 's/10#\$n/$n/g' 's/, shm: \$shm}/, shm: $mem}/' 's/--arg shm "\$POD_SHM"/--arg shm "$POD_MEMORY"/'; do
  m="$(mutate "$DIR/scripts/common.sh" "$e")" || { fail "shm env mutant $e is stale"; continue; }
  ! shm_env_ok "$m" || fail "shm env mutant not caught: $e"
done
[[ $rc == 0 ]] && echo "OK: /dev/shm: 2Gi by default from pod.shm (POD_SHM), whole Mi or Gi, at most half of POD_MEMORY, defaults agree"

# 27. The account-wide resources. The role rex-bedrock, the web search gateway and roles, the ECR repository and the S3 Files file
# system, bucket and role have one name per account, so clean.sh for one namespace must leave them while another install uses them
# (another namespace labelled part-of=rex, or another namespace's Pod Identity association of rex-gateway or rex-search), also when
# that cannot be looked up, and must leave the web search resources alone with WEB_SEARCH=off. The last install still deletes them.
# Run the real clean.sh of a copy of scripts/ and deploy/ against stub aws, kubectl and helm (scripts/tests/stubs), which log each call.
sc_n=0
shared_tree() {  # shared_tree [<file in scripts/> <sed expression>]: prints a copy of the blueprint, with that one mistake put in
  local c="$scratch/sc$((++sc_n))/examples/integrations/rex" f
  mkdir -p "$c"; cp -r "$DIR/scripts" "$DIR/deploy" "$c/"
  if [[ $# -gt 0 ]]; then
    f="$c/scripts/$1"; sed "$2" "$f" >"$f.m"; cmp -s "$f" "$f.m" && { echo "mutant did not change $1" >&2; return 1; }; mv "$f.m" "$f"
  fi
  echo "$c"
}
shared_run() {  # shared_run <tree> <other namespaces> <WEB_SEARCH> [<word that makes a stub call fail>]: sets SR_OUT, SR_RC, SR_LOG
  SR_LOG="$scratch/sr$((++sc_n)).log"; : >"$SR_LOG"; SR_RC=0
  SR_OUT="$(STUB_FULL=1 STUB_LOG="$SR_LOG" STUB_NS=rex-t1 STUB_OTHERS="$2" STUB_ASSOC="${5:-}" STUB_FAIL="${4:-}" PATH="$1/scripts/tests/stubs:$PATH" \
    NAMESPACE=rex-t1 DEVELOPER=t1 WEB_SEARCH="$3" bash "$1/scripts/clean.sh" 2>&1)" || SR_RC=$?
}
shared_kept() {  # nothing with an account-wide name was deleted, each says so, and the clean up failed
  [[ $SR_RC != 0 ]] && ! grep -qE 'aws (iam delete-role|ecr delete-repository|bedrock-agentcore-control delete|s3files delete|s3api delete)' "$SR_LOG" &&
  for w in 'role rex-bedrock stays' 'AgentCore gateway rex-web-search and its target stay' 'role rex-web-search-proxy stays' 'role rex-web-search-gw stays' \
      'ECR repository rex stays' 'the S3 Files file system, its access points, security group, role and bucket stay'; do
    grep -qF "SKIPPED: $w" <<<"$SR_OUT" || return 1
  done
}
shared_ok() {  # shared_ok <tree>
  local t="$1"
  # another namespace labelled part-of=rex, by label alone and by its association alone
  shared_run "$t" rex on; shared_kept && grep -qF 'namespace(s) rex' <<<"$SR_OUT" || return 1
  shared_run "$t" "" on "" "rex-x"; shared_kept && grep -qF 'rex-gateway in rex-x' <<<"$SR_OUT" || return 1
  shared_run "$t" "" on "" "rex-y:rex-search"; shared_kept && grep -qF 'rex-search in rex-y' <<<"$SR_OUT" || return 1
  shared_run "$t" "" on "" "kube-system:efs-csi-node-sa"; [[ $SR_RC == 0 ]] || return 1   # an association of something else is no other install
  # a lookup that fails is "in use", never "none"
  shared_run "$t" "" on "get namespace -l"; shared_kept && grep -qF 'could not be listed' <<<"$SR_OUT" || return 1
  shared_run "$t" "" on "list-pod-identity-associations --cluster-name sandbox-demo --output json"; shared_kept && grep -qF 'could not be listed' <<<"$SR_OUT" || return 1
  # the last install deletes them, as before; its own namespace alone is not another install
  shared_run "$t" "" on "" "rex-t1"   # its own association of rex-gateway is no other install
  [[ $SR_RC == 0 ]] && grep -qE 'aws iam delete-role --role-name rex-bedrock$' "$SR_LOG" && grep -qE 'aws iam delete-role --role-name rex-web-search-proxy$' "$SR_LOG" &&
    grep -qE 'aws iam delete-role --role-name rex-web-search-gw$' "$SR_LOG" && grep -qE 'aws ecr delete-repository --repository-name rex ' "$SR_LOG" || return 1
  # the gateway (target first), the S3 Files file system, its role and the bucket go too
  grep -qE 'aws bedrock-agentcore-control delete-gateway-target --gateway-identifier gw-1 --target-id t-1' "$SR_LOG" && grep -qE 'aws bedrock-agentcore-control delete-gateway --gateway-identifier gw-1' "$SR_LOG" &&
    grep -qE 'aws s3files delete-file-system --file-system-id fs-1' "$SR_LOG" && grep -qE 'aws iam delete-role --role-name rex-s3f-sync$' "$SR_LOG" && grep -qE 'aws s3api delete-bucket' "$SR_LOG" || return 1
  # WEB_SEARCH=off: no AgentCore call and no web search role is touched, the rest still goes
  shared_run "$t" "" off
  [[ $SR_RC == 0 ]] && ! grep -qE 'bedrock-agentcore-control|rex-web-search' "$SR_LOG" && grep -qE 'aws ecr delete-repository' "$SR_LOG" || return 1
}
shared_t="$(shared_tree)" && { shared_ok "$shared_t" || fail "clean.sh deletes an account-wide resource while another install uses it or while that could not be looked up, keeps one when it is the last install, or touches web search with WEB_SEARCH=off"; } || fail "could not copy the blueprint for the shared-resource check"
for e in 'common.sh|s/select(\. != \$ns)/select(. != "")/' \
    'common.sh|s/SHARED_WHY="the namespaces of the other installs could not be listed"; return 0/return 0/' \
    'common.sh|s/SHARED_WHY="the Pod Identity associations of the cluster could not be listed"; return 0/return 0/' \
    'common.sh|s/(\.serviceAccount == \$g or/(.serviceAccount == "x" or/' 'common.sh|s/\.serviceAccount == "rex-search"/.serviceAccount == "x"/' \
    'common.sh|s/select(\.namespace != \$ns and (/select((/' \
    'clean.sh|s/^shared_use$/SHARED_WHY=/' \
    'clean.sh|/^say "4\/8/,/^say "5\/8/s/-n "\$SHARED_WHY"/-z "$SHARED_WHY"/' \
    'clean.sh|/^say "6\/8/,/^say "7\/8/s/-n "\$SHARED_WHY"/-z "$SHARED_WHY"/' \
    'clean.sh|/^say "8\/8/,$s/-n "\$SHARED_WHY"/-z "$SHARED_WHY"/' \
    'clean.sh|s/^if \[\[ "\$WEB_SEARCH" != on \]\]; then/if false; then/' \
    'websearch.sh|s/if \[\[ -n "\${SHARED_WHY:-}" \]\]; then/if false; then/' \
    'websearch.sh|s/ws_delete_role "\$WS_GW_ROLE" gateway \$keep_gw "\$why_gw"/ws_delete_role "$WS_GW_ROLE" gateway 0 "$why_gw"/' \
    'websearch.sh|s/ws_delete_role "\$WS_PROXY_ROLE" invoke-gateway \$keep_proxy "\$why_proxy"/ws_delete_role "$WS_PROXY_ROLE" invoke-gateway 0 "$why_proxy"/'; do
  m="$(shared_tree "${e%%|*}" "${e#*|}")" || { fail "shared-resource mutant $e is stale"; continue; }
  ! shared_ok "$m" || fail "shared-resource mutant not caught: $e"
done
[[ $rc == 0 ]] && echo "OK: clean.sh keeps the account-wide resources while another install uses them or the lookup fails, deletes them for the last install, and leaves web search alone with WEB_SEARCH=off"


# 26. The S3 Files bucket (issue 366). S3 Files needs versioning, so the bucket gets a lifecycle rule that expires old versions,
# and clean.sh empties a bucket of any size: it loops until a listing is empty, in batches of at most 1000 (what one
# delete-objects call takes), under a time limit, and stops on a delete that reports an error. A stub aws plays a bucket with a
# given number of versions; s3f_down runs against it. The rule's file is checked field by field, and the Kubernetes version
# the home page and the hello sandbox page create the cluster with must agree.
s3f_stub="$scratch/s3fbin"; mkdir -p "$s3f_stub"
cat >"$s3f_stub/aws" <<'STUB'
#!/usr/bin/env bash
# The stub bucket: $S3F_STUB_DIR/remaining counts its versions; calls.log records what was deleted.
d="$S3F_STUB_DIR"; r="$(cat "$d/remaining")"
case "$1 $2" in
  "s3api head-bucket") exit 0 ;;
  "s3api get-bucket-tagging") echo rex ;;
  "s3api list-object-versions")
    max=1000; while [[ $# -gt 0 ]]; do [[ "$1" == --max-items ]] && max="$2"; shift; done
    n=$(( r < max ? r : max ))
    # Half versions, half delete markers, with keys that hold a quote, a tab, a newline and a non-ASCII letter.
    jq -n --argjson n "$n" '{Versions: [range(($n + 1) / 2 | floor) | {Key: "k\"\t\n é\(.)", VersionId: "v\(.)"}],
      DeleteMarkers: [range($n / 2 | floor) | {Key: "k\"\t\n é\(.)", VersionId: "m\(.)"}]}' ;;
  "s3api delete-objects")
    f=""; while [[ $# -gt 0 ]]; do [[ "$1" == --delete ]] && f="${2#file://}"; shift; done
    n="$(jq '.Objects | length' "$f")"; echo "delete $n" >>"$d/calls.log"
    (( n <= 1000 )) || { echo "MalformedXML: more than 1000 keys" >&2; exit 255; }
    # The request holds each key and version id exactly as listed, in the shape delete-objects takes.
    jq -e '.Quiet == true and (.Objects | all(.Key | test("^k\"\t\n é[0-9]+$")) and all(.VersionId | test("^[vm][0-9]+$")))' "$f" >/dev/null ||
      { echo "MalformedXML: the request is not what the listing gave" >&2; exit 255; }
    if [[ -n "${STUB_ERRORS:-}" ]]; then echo '{"Errors":[{"Key":"k0","Code":"AccessDenied"}]}'; else echo $((r - n)) >"$d/remaining"; fi ;;   # with Quiet, a delete with no errors prints nothing
  "s3api delete-bucket") echo delete-bucket >>"$d/calls.log"; (( r == 0 )) || exit 1 ;;
  "s3files list-file-systems") echo None ;;
  "eks describe-cluster") echo vpc-1 ;;
  "ec2 describe-security-groups") echo None ;;
  "iam get-role") echo "An error occurred (NoSuchEntity) when calling the GetRole operation" >&2; exit 254 ;;
esac
exit 0
STUB
chmod +x "$s3f_stub/aws"
s3f_run() {  # s3f_run <s3files.sh> <versions in the bucket> <seconds allowed> [stub errors]: prints the exit code, then the calls and stderr
  local sd; sd="$(mktemp -d "$scratch/s3fd.XXXXXX")"; echo "$2" >"$sd/remaining"; : >"$sd/calls.log"
  local rc=0 err
  err="$(env "S3F_STUB_DIR=$sd" "PATH=$s3f_stub:$PATH" "S3F_EMPTY_SECONDS=$3" ${4:+STUB_ERRORS=1} bash -c '
    set -uo pipefail; source "$1/scripts/common.sh"; source "$2"
    ACCOUNT_ID=111122223333 AWS_REGION=us-west-2 CLUSTER_NAME=check; s3f_down' _ "$DIR" "$1" 2>&1 >/dev/null)" || rc=$?
  echo "$rc"; cat "$sd/calls.log"; echo "$err"
}
s3f_ok() {  # s3f_ok <s3files.sh>: 0 when the bucket is emptied whatever its size, and refused when it should be
  local out
  # 3500 versions: four batches, none over 1000, then the bucket goes. 60000 is past the old limit of 25000 a run.
  out="$(s3f_run "$1" 3500 600)"
  [[ "$(sed -n 1p <<<"$out")" == 0 && "$(grep -c '^delete [0-9]' <<<"$out")" == 4 && "$(grep -c '^delete 1000$' <<<"$out")" == 3 ]] &&
    grep -qx 'delete 500' <<<"$out" && grep -qx delete-bucket <<<"$out" || return 1
  out="$(s3f_run "$1" 60000 600)"
  [[ "$(sed -n 1p <<<"$out")" == 0 && "$(grep -c '^delete 1000$' <<<"$out")" == 60 ]] && grep -qx delete-bucket <<<"$out" || return 1
  out="$(s3f_run "$1" 0 600)"
  [[ "$(sed -n 1p <<<"$out")" == 0 ]] && ! grep -q '^delete [0-9]' <<<"$out" && grep -qx delete-bucket <<<"$out" || return 1
  # out of time: stops, says so, keeps the bucket
  out="$(s3f_run "$1" 5 -1)"
  [[ "$(sed -n 1p <<<"$out")" == 1 ]] && grep -q 'still holds object versions' <<<"$out" && ! grep -qx delete-bucket <<<"$out" || return 1
  # a delete that reports an error: stops on it, keeps the bucket
  out="$(s3f_run "$1" 5 3 yes)"
  [[ "$(sed -n 1p <<<"$out")" == 1 ]] && grep -q 'SKIPPED: object versions of bucket' <<<"$out" && ! grep -qx delete-bucket <<<"$out"
}
lc_ok() {  # lc_ok <s3files.sh> <s3f-lifecycle.json>: versioning on, then the rule, in s3f_up, from the one file
  local v l e g
  v="$(grep -n 'put-bucket-versioning .*Status=Enabled' "$1" | head -1 | cut -d: -f1)"
  l="$(grep -n 'put-bucket-lifecycle-configuration .*s3f-lifecycle.json' "$1" | head -1 | cut -d: -f1)"
  g="$(grep -n 'aws_exists NoSuchLifecycleConfiguration s3api get-bucket-lifecycle-configuration' "$1" | head -1 | cut -d: -f1)"
  [[ -n "$g" ]] && grep -q '== expire-old-versions \]\]' "$1" && grep -q 'has lifecycle rules of its own' "$1" || return 1   # a bucket with rules of its own is not overwritten
  e="$(grep -n 'put-bucket-encryption' "$1" | head -1 | cut -d: -f1)"
  [[ -n "$v" && -n "$l" && -n "$e" ]] && (( v < g && g < l && l < e )) &&
    ! grep -q 'Status=Suspended' "$1" &&
    jq -e '.Rules | length == 1 and (.[0] | .Status == "Enabled" and .Filter == {}
      and .NoncurrentVersionExpiration == {NoncurrentDays: 1}
      and .Expiration == {ExpiredObjectDeleteMarker: true}
      and .AbortIncompleteMultipartUpload == {DaysAfterInitiation: 1})' "$2" >/dev/null
}
k8s_ok() {  # k8s_ok <home page> <hello sandbox page>: both create the cluster with the same Kubernetes version
  local a b
  a="$(sed -n 's/^eksctl create cluster .*--version \([0-9.]*\) .*/\1/p' "$1")"; b="$(sed -n 's/^eksctl create cluster .*--version \([0-9.]*\) .*/\1/p' "$2")"
  [[ -n "$a" && "$a" == "$b" ]]
}
s3f_sh="$DIR/scripts/s3files.sh"; s3f_lc="$DIR/deploy/s3f-lifecycle.json"
if command -v jq >/dev/null; then
  s3f_ok "$s3f_sh" || fail "s3f_down does not empty a bucket of any size in batches of at most 1000, or does not stop on the time limit or on a delete that reports an error"
  for e in 's/while ((n > 0)); do/for _ in $(seq 1 2); do/' 's/ --max-items 1000 / --max-items 500 /' 's/ --max-items 1000 / --max-items 2000 /' \
      's/ + (\.DeleteMarkers \/\/ \[\])//' 's/{Key, VersionId}/{Key}/' 's/Quiet: true/Quiet: false/' \
      's/((SECONDS < deadline)) ||/true ||/' 's/ == 0 \]\] ||$/ == 0 || true ]] ||/' 's/ == 0 \]\] ||$/ != 0 ]] ||/' \
      's/{ skip "object versions of bucket \$S3F_BUCKET_NAME"; return 1; }/true/' 's/^      aws s3api delete-bucket/      true/'; do
    m="$(mutate "$s3f_sh" "$e")" || { fail "s3files.sh mutant $e is stale"; continue; }
    ! s3f_ok "$m" || fail "s3files.sh mutant not caught: $e"
  done
  lc_ok "$s3f_sh" "$s3f_lc" || fail "s3f_up does not enable versioning and then put the lifecycle rule from deploy/s3f-lifecycle.json, or the rule is not: expire noncurrent versions after 1 day, expired delete markers, abort incomplete uploads after 1 day, no filter"
  for e in '/put-bucket-lifecycle-configuration/d' '/put-bucket-versioning/d' 's/s3f-lifecycle.json/s3f-bucket-policy.json/' 's/Status=Enabled/Status=Suspended/' \
      's/aws_exists NoSuchLifecycleConfiguration s3api get-bucket-lifecycle-configuration/aws_exists NoSuchBucket s3api head-bucket/' 's/== expire-old-versions \]\]/== never ]]/' 's/has lifecycle rules of its own/has rules/'; do
    m="$(mutate "$s3f_sh" "$e")" || { fail "s3files.sh lifecycle mutant $e is stale"; continue; }
    ! lc_ok "$m" "$s3f_lc" || fail "lifecycle mutant not caught: $e"
  done
  for e in 's/"NoncurrentDays": 1/"NoncurrentDays": 7/' 's/"ExpiredObjectDeleteMarker": true/"ExpiredObjectDeleteMarker": false/' 's/"DaysAfterInitiation": 1/"DaysAfterInitiation": 7/' \
      's/"Status": "Enabled"/"Status": "Disabled"/' 's/"Filter": {},/"Filter": {"Prefix": "developers\/"},/' 's/"NoncurrentDays": 1/"NoncurrentDays": 1, "NewerNoncurrentVersions": 5/' 's/"AbortIncompleteMultipartUpload"/"AbortIncompleteMultipartUploadX"/'; do
    m="$(mutate "$s3f_lc" "$e")" || { fail "lifecycle file mutant $e is stale"; continue; }
    ! lc_ok "$s3f_sh" "$m" || fail "lifecycle file mutant not caught: $e"
  done
else
  fail "jq is not installed; the S3 Files bucket check needs it"
fi
home_page="$DIR/../../README.md"; hello_page="$DIR/../../getting-started/hello-sandbox/README.md"
if [[ -f "$home_page" && -f "$hello_page" ]]; then
  k8s_ok "$home_page" "$hello_page" || fail "the home page and the hello sandbox page create the cluster with different Kubernetes versions"
  m="$(mutate "$hello_page" 's/^\(eksctl create cluster .*--version \)1.36/\11.37/')" || fail "Kubernetes version mutant is stale"
  [[ -n "$m" ]] && { ! k8s_ok "$home_page" "$m" || fail "Kubernetes version mutant not caught"; }
fi
# The EFS CSI driver roles carry the cluster name, and the hint in s3files.sh does not name the guide's shared role.
grep -q 'iam create-role --role-name "\$CLUSTER_NAME-efs-csi-\$r"' "$home_page" 2>/dev/null || fail "the home page's EFS CSI driver roles do not carry the cluster name"
guide_role='AmazonEKS_EFS''_CSI_NodeRole'   # held in a variable so this file does not match itself
! grep -rq --exclude="$(basename "${BASH_SOURCE[0]}")" "$guide_role" "$DIR/scripts" || fail "a script names the guide's account-wide EFS CSI role $guide_role"

[[ $rc == 0 ]] && echo "OK: S3 Files bucket: lifecycle rule after versioning, clean up empties any size in batches of 1000 under a time limit, cluster version agrees"

# 28. EXTRA_TAGS. Every AWS resource the blueprint makes carries ManagedBy=rex and the pairs of EXTRA_TAGS (auto-delete=no when it is unset,
# none when it is empty, the reader's own otherwise). The default is the maintainers' account rule, never a requirement. A malformed pair, a key
# that starts with aws: or eks:, ManagedBy, or a repeated key stops load_env. No script writes a tag of its own; each takes it from the one list.
unset EXTRA_TAGS; sc_n=0
tags_run() {  # tags_run <common.sh> <EXTRA_TAGS, or "unset">: prints the forms, or fails when load_env stopped
  local cs; cs="$(place_common "$1")"
  ( source "$cs"; if [[ "$2" == unset ]]; then unset EXTRA_TAGS; else EXTRA_TAGS="$2"; fi
    load_env >/dev/null 2>&1 || exit 1
    echo "$TAGS_MAP|$TAGS_BUCKET|$TAGS_EXTRA|${TAGS_IAM[*]}|${TAGS_S3F[*]}|$TAGS_EC2" ) 2>/dev/null
}
tags_ok() {  # tags_ok <common.sh>
  local bad
  [[ "$(tags_run "$1" unset)" == 'ManagedBy=rex,auto-delete=no|{Key=ManagedBy,Value=rex},{Key=auto-delete,Value=no}|auto-delete=no|Key=ManagedBy,Value=rex Key=auto-delete,Value=no|key=ManagedBy,value=rex key=auto-delete,value=no|{Key=ManagedBy,Value=rex},{Key=auto-delete,Value=no}' ]] || return 1
  [[ "$(tags_run "$1" "")" == 'ManagedBy=rex|{Key=ManagedBy,Value=rex}||Key=ManagedBy,Value=rex|key=ManagedBy,value=rex|{Key=ManagedBy,Value=rex}' ]] || return 1
  [[ "$(tags_run "$1" "owner=team-a,cost-center=42")" == 'ManagedBy=rex,owner=team-a,cost-center=42|{Key=ManagedBy,Value=rex},{Key=owner,Value=team-a},{Key=cost-center,Value=42}|owner=team-a,cost-center=42|Key=ManagedBy,Value=rex Key=owner,Value=team-a Key=cost-center,Value=42|key=ManagedBy,value=rex key=owner,value=team-a key=cost-center,value=42|{Key=ManagedBy,Value=rex},{Key=owner,Value=team-a},{Key=cost-center,Value=42}' ]] || return 1
  tags_run "$1" "x:y/z@q+r.s_t-u=v:1" >/dev/null || return 1
  # at most 20 pairs; a new line is refused, not cut off; and a * is no file name pattern (a file called x=1 would make it a pair)
  tags_run "$1" "$(seq -s, -f 'k%g=v' 1 20)" >/dev/null && ! tags_run "$1" "$(seq -s, -f 'k%g=v' 1 21)" >/dev/null || return 1
  ! tags_run "$1" "a=1"$'\n'"b=2" >/dev/null || return 1
  mkdir -p "$scratch/glob" && : >"$scratch/glob/x=1" && ( cd "$scratch/glob" && ! tags_run "$1" '*' >/dev/null ) || return 1
  for bad in "aws:x=1" "AWS:x=1" "eks:x=1" "Eks:x=1" "ManagedBy=x" "a=1,a=2" "a" "=1" "a=" "a b=1" "a=1,,b=2" ",a=1" "a=1," "a=b c" "a=1;b=2" 'a=$(x)'; do
    ! tags_run "$1" "$bad" >/dev/null || return 1
  done
}
tags_ok "$DIR/scripts/common.sh" || fail "common.sh does not default EXTRA_TAGS to auto-delete=no, keep it empty when it is set empty, build the tag forms from it, or refuse a malformed pair, an aws: or eks: key, ManagedBy and a repeated key"
for e in 's/^EXTRA_TAGS_DEFAULT=auto-delete=no/EXTRA_TAGS_DEFAULT=/' 's/: "\${EXTRA_TAGS=\$EXTRA_TAGS_DEFAULT}"/: "${EXTRA_TAGS:=$EXTRA_TAGS_DEFAULT}"/' \
    's/\[\[ "\$lower" != aws:\* && "\$lower" != eks:\* \]\] || die/true || die/' 's/\[\[ "\$lower" != aws:\* && "\$lower" != eks:\* \]\]/[[ "$lower" != aws:* ]]/' \
    's/\[\[ "\$k" != "ManagedBy" \]\] || die/true || die/' 's/\[\[ "\$seen" != \*" \$k "\* \]\] || die/true || die/' \
    's/"\$EXTRA_TAGS" != ,\* && "\$EXTRA_TAGS" != \*, && "\$EXTRA_TAGS" != \*,,\*/1/' 's/{1,128})=/{0,128})=/' 's/{1,256})\$ \]\]/{0,256})$ ]]/' 's/lower="\$(printf .%s. "\$k" | tr .\[:upper:\]. .\[:lower:\].)"/lower="$k"/' \
    's/(( \${#items\[@\]} <= 20 ))/true/' '/must be on one line/d' 's/^  IFS=, read -r -a items <<<"\$EXTRA_TAGS".*/  items=(${EXTRA_TAGS\/\/,\/ })/' \
    's/TAGS_MAP+=",\$k=\$v"/TAGS_MAP+=",$k"/' 's/TAGS_BUCKET+=",{Key=\$k,Value=\$v}"/TAGS_BUCKET+=",{Key=$k}"/' 's/^  build_tags$//' 's/TAGS_EXTRA+="\${TAGS_EXTRA:+,}\$k=\$v"/TAGS_EXTRA+="$k=$v"/'; do
  m="$(mutate "$DIR/scripts/common.sh" "$e")" || { fail "EXTRA_TAGS mutant $e is stale"; continue; }
  ! tags_ok "$m" || fail "EXTRA_TAGS mutant not caught: $e"
done
# The scripts take every tag from that list: none writes auto-delete itself, and each resource's call uses its form.
tags_tree() {  # tags_tree [<file in scripts/> <sed expression>]: a copy of scripts/ with one mistake put in; prints its path
  local c="$scratch/tt$((++sc_n))"; mkdir -p "$c"; cp -r "$DIR/scripts" "$c/"
  if [[ $# -gt 0 ]]; then sed "$2" "$c/scripts/$1" >"$c/scripts/$1.m"; cmp -s "$c/scripts/$1" "$c/scripts/$1.m" && { echo "mutant did not change $1" >&2; return 1; }; mv "$c/scripts/$1.m" "$c/scripts/$1"; fi
  echo "$c/scripts"
}
tags_used_ok() {  # tags_used_ok <scripts folder>
  local s="$1"
  ! grep -hv '^ *#' "$s"/setup.sh "$s"/websearch.sh "$s"/build-image.sh "$s"/s3files.sh "$s"/expose.sh "$s"/clean.sh | grep -q 'auto-delete' || return 1
  n() { grep -hv '^ *#' "$s/$1" | grep -cF -- "$2" || true; }
  [[ "$(n setup.sh '--tags "${TAGS_IAM[@]}"')" == 1 && "$(n setup.sh '--tags "$TAGS_MAP"')" == 1 ]] || return 1
  [[ "$(n websearch.sh '--tags "${TAGS_IAM[@]}"')" == 1 && "$(n websearch.sh '--tags "$TAGS_MAP"')" == 2 ]] || return 1
  [[ "$(n build-image.sh '--tags "${TAGS_IAM[@]}"')" == 1 ]] || return 1
  [[ "$(n s3files.sh '--tags "${TAGS_IAM[@]}"')" == 1 && "$(n s3files.sh '"${TAGS_S3F[@]}"')" == 2 && "$(n s3files.sh '[$TAGS_BUCKET]')" == 1 && "$(n s3files.sh ',$TAGS_EC2]')" == 1 ]] || return 1
  grep -qF -- '--arg tags "$TAGS_EXTRA"' "$s/common.sh" && grep -qF 'sourceRanges: ($rng | split(",")), tags: $tags}' "$s/common.sh"
}
tags_t="$(tags_tree)" && { tags_used_ok "$tags_t" || fail "a script writes a tag of its own, or a resource does not take its tags from EXTRA_TAGS (setup.sh, websearch.sh, build-image.sh, s3files.sh, the load balancer's values)"; }
for e in 'setup.sh|s/--tags "\${TAGS_IAM\[@\]}"/--tags Key=ManagedBy,Value=rex/' 'setup.sh|s/--tags "\$TAGS_MAP"/--tags ManagedBy=rex,auto-delete=no/' 'websearch.sh|s/--tags "\$TAGS_MAP"/--tags ManagedBy=rex/' \
    'websearch.sh|s/--tags "\${TAGS_IAM\[@\]}"/--tags Key=ManagedBy,Value=rex/' 'build-image.sh|s/--tags "\${TAGS_IAM\[@\]}"/--tags Key=ManagedBy,Value=rex/' 's3files.sh|s/--tags "\${TAGS_IAM\[@\]}"/--tags Key=ManagedBy,Value=rex/' \
    's3files.sh|s/\[\$TAGS_BUCKET\]/[{Key=ManagedBy,Value=rex}]/' 's3files.sh|s/,\$TAGS_EC2\]/,{Key=ManagedBy,Value=rex}]/' 's3files.sh|s/"key=Name,value=\$name" "\${TAGS_S3F\[@\]}"/"key=Name,value=$name" key=ManagedBy,value=rex/' \
    's3files.sh|s/--tags "\${TAGS_S3F\[@\]}"/--tags key=ManagedBy,value=rex/' 'common.sh|s/--arg tags "\$TAGS_EXTRA"/--arg tags ""/' 'common.sh|s/, tags: \$tags}/}/' 'clean.sh|s/^rc=0$/rc=0; echo auto-delete=no/'; do
  m="$(tags_tree "${e%%|*}" "${e#*|}")" || { fail "tag-use mutant $e is stale"; continue; }
  ! tags_used_ok "$m" || fail "tag-use mutant not caught: $e"
done
# The optional load balancer: its tags annotation is ManagedBy=rex plus expose.tags, and a reserved or malformed tag is refused by the schema.
nlb_ok() {  # nlb_ok <chart folder>
  local c="$1" lv="$1/ci/lint-values.yaml" f out t
  f="$(mktemp "$scratch/nlb.XXXXXX")"
  jq -n '{expose: {tags: ""}}' >"$f"; out="$(helm template dev1 "$c" -f "$lv" -f "$f" 2>&1)" || return 1
  grep -qF 'aws-load-balancer-additional-resource-tags: ManagedBy=rex' <<<"$out" && ! grep -q 'additional-resource-tags: ManagedBy=rex,' <<<"$out" || return 1
  jq -n '{expose: {tags: "auto-delete=no,owner=team-a"}}' >"$f"; out="$(helm template dev1 "$c" -f "$lv" -f "$f" 2>&1)" || return 1
  grep -qF 'additional-resource-tags: ManagedBy=rex,auto-delete=no,owner=team-a' <<<"$out" || return 1
  for t in "aws:x=1" "a=1,Eks:b=2" "a" "a=1," "a b=1" "=1" "a=" "ManagedBy=x" "a=1,ManagedBy=x"; do
    jq -n --arg t "$t" '{expose: {tags: $t}}' >"$f"; ! helm template dev1 "$c" -f "$lv" -f "$f" >/dev/null 2>&1 || return 1
  done
}
if command -v helm >/dev/null; then
  nlb_ok "$DIR/charts/rex-developer" || fail "the load balancer's tags annotation is not ManagedBy=rex plus expose.tags, or the schema accepts a reserved or malformed tag"
  for e in 'templates/ssh-nlb.yaml|s/"ManagedBy=rex%s"/"ManagedBy=rex"/' 'templates/ssh-nlb.yaml|s/"ManagedBy=rex%s"/"ManagedBy=rex,auto-delete=no%s"/' 'templates/ssh-nlb.yaml|s/(printf ",%s" .Values.expose.tags)/(printf "%s" .Values.expose.tags)/' \
      'values.schema.json|s/(\[Aa\]\[Ww\]\[Ss\]|\[Ee\]\[Kk\]\[Ss\])/([Aa][Ww][Ss])/' 'values.schema.json|s/(\^|,)((\[Aa\]/(^)(([Aa]/' 'values.schema.json|s/\^\$|\^(\[A-Za-z0-9_.:\/@+-\]{1,128}=/^$|^([A-Za-z0-9_.:\/@+-]{0,128}=/' \
      'values.schema.json|s/\]{1,256})(,/]{0,256})(,/' 'values.schema.json|s/:|ManagedBy=)/:)/'; do
    m="$(chart_copy "${e%%|*}" "${e#*|}")" || { fail "load balancer tags mutant $e is stale"; continue; }
    ! nlb_ok "$m" || fail "load balancer tags mutant not caught: $e"
  done
fi
[[ $rc == 0 ]] && echo "OK: EXTRA_TAGS defaults to auto-delete=no, can be replaced or emptied, is validated, and is the only source of tags on the roles, repository, gateway, associations, S3 Files resources, load balancer and volumes (through the StorageClass)"


[[ $rc == 0 ]] && echo "OK: no old user name; image HOME and chart rex.home are both $image_home; login shells open in /workspace; /dev/shm 2Gi from pod.shm; kiro-cli installed and kept; Codex and Kiro CLI trust recorded; Kiro CLI saved on V3; Kiro CLI and OpenCode resume rules; earlier Playwright MCP entries removed from six CLIs, no MCP server in the image; skills, settings, shell, SSH and install prefixes kept on S3 Files; cargo install writable; annotations merged from values; bun, pnpm, uv, Maven and Gradle installs kept; gh pinned, its sign-in kept on S3 Files, git helper added once; pipx pinned and checked, its venvs kept on S3 Files, its caches local; @playwright/cli pinned and checked, the playwright-cli and playwright-trace skills installed for the six CLIs without touching a developer's own"
exit $rc
