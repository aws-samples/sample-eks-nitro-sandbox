#!/bin/bash
# rex-pkgs: what this pod has that the image does not, to hand to the admin for the next image.
#   apt packages: gone when the pod is replaced (stop, or suspend and resume): the list is of this pod only.
#   mise tools:   the list is kept in /workspace/.home; the files are local, so run `mise install` after a resume.
# Read-only: it installs and removes nothing.
set -uo pipefail
base="${REX_PKGS_BASELINE:-/opt/rex/apt-manual-baseline.txt}"
echo "apt packages added since the image (lost when the pod is replaced):"
[[ -r "$base" ]] || { echo "rex-pkgs: cannot read $base" >&2; exit 1; }
now="$(apt-mark showmanual)" || { echo "rex-pkgs: apt-mark failed" >&2; exit 1; }
added="$(comm -13 "$base" <(sort <<<"$now"))"
if [[ -n "$added" ]]; then sed 's/^/  /' <<<"$added"; else echo "  none"; fi
echo
echo "mise tools you added, from ${MISE_GLOBAL_CONFIG_FILE:-$HOME/.config/mise/config.toml} (the list is kept; mise install fetches the files):"
# only the [tools] table: the file may hold settings or environment values that are not for the admin
tools="$(awk '/^\[/{t = ($0 ~ /^\[tools\][[:space:]]*$/)} t' "${MISE_GLOBAL_CONFIG_FILE:-/nonexistent}" 2>/dev/null | grep -vE '^\[tools\]|^[[:space:]]*$')"
if [[ -n "$tools" ]]; then sed 's/^/  /' <<<"$tools"; else echo "  none"; fi
echo
echo "For the admin: add the apt names to the package list in image/Dockerfile and the mise lines to [tools] in image/mise.toml,"
echo "then build the image (README, \"Installing software\")."
