#!/usr/bin/env bash
# No cluster, no AWS. Fails when the blueprint's old user name is still anywhere, or when the home
# directory the chart mounts differs from the HOME the image sets.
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
[[ $rc == 0 ]] && echo "OK: no old user name; image HOME and chart rex.home are both $image_home"
exit $rc
