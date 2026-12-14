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

[[ $rc == 0 ]] && echo "OK: no old user name; image HOME and chart rex.home are both $image_home; login shells open in /workspace"
exit $rc
