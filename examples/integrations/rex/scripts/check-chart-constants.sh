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
# developer's settings, and init.lua restarts it as `kiro-cli chat --resume`.
df="$DIR/image/Dockerfile"; ep="$DIR/image/entrypoint.sh"
grep -q '^ARG KIRO_CLI_VERSION=' "$df" && grep -q 'sha256sum -c' "$df" && grep -q 'install .*/usr/local/bin/' "$df" &&
  grep -q 'kiro-cli --version' "$df" || fail "the Dockerfile no longer installs a pinned, checked kiro-cli into /usr/local/bin"
grep -q '^ARG KIRO_CLI_SHA256_AMD64=[0-9a-f]\{64\}$' "$df" && grep -q '^ARG KIRO_CLI_SHA256_ARM64=[0-9a-f]\{64\}$' "$df" ||
  fail "the Dockerfile has no SHA-256 for kiro-cli on both architectures"
grep -q 'link "\$KEEP/kiro-cli" "\$HOME/.local/share/kiro-cli"' "$ep" ||
  fail "the entrypoint no longer links kiro-cli's data folder to \$KEEP/kiro-cli"
grep -q '"kiro-cli", "chat", "--resume"' "$DIR/image/init.lua" || fail "init.lua has no rule that resumes kiro-cli"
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

[[ $rc == 0 ]] && echo "OK: no old user name; image HOME and chart rex.home are both $image_home; login shells open in /workspace; kiro-cli installed and kept; Codex and Kiro CLI trust recorded"
exit $rc
