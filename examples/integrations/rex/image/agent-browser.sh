#!/bin/sh
# /usr/local/bin/agent-browser: the agent-browser CLI the agent-browser skill tells a coding CLI to run. It runs the
# native binary from the pinned package with the image's Chromium headless shell, so agent-browser never needs
# `agent-browser install` (Chrome for Testing) in the pod, the skill guides that ship with that version
# (`agent-browser skills get core`), and no update check. A value the caller already set wins.
if [ -z "${AGENT_BROWSER_EXECUTABLE_PATH:-}" ]; then
  shell="$(ls -d "${PLAYWRIGHT_BROWSERS_PATH:-/opt/ms-playwright}"/chromium_headless_shell-*/chrome-headless-shell-linux*/chrome-headless-shell | tail -1)"
  [ -x "$shell" ] || { echo "agent-browser: no Chromium headless shell under ${PLAYWRIGHT_BROWSERS_PATH:-/opt/ms-playwright}" >&2; exit 1; }
  AGENT_BROWSER_EXECUTABLE_PATH="$shell"
fi
# Chromium's own sandbox needs unprivileged user namespaces or a setuid helper, and the pod has neither (see
# ELECTRON_DISABLE_SANDBOX in the Dockerfile), so the browser starts with --no-sandbox, as Playwright starts it.
# That removes the isolation between the browser and the rest of the pod: a page that compromised the browser
# could reach what the pod's user can. The Nitro sandbox is the boundary around the pod, not inside it.
# agent-browser adds the flag itself only where it detects a container, so it is added here to the caller's own
# arguments (newline separated if they are, otherwise comma separated: the two forms agent-browser reads; there is no
# space or quote grammar, so a space only counts as padding around an argument).
nl='
'
case ",$(printf '%s' "${AGENT_BROWSER_ARGS:-}" | tr '\n' ',' | tr -d ' \t\r')," in   # each argument, compared whole, blanks ignored
  ,,) AGENT_BROWSER_ARGS=--no-sandbox ;;
  *,--no-sandbox,*) ;;
  *) case "$AGENT_BROWSER_ARGS" in
       *"$nl"*) AGENT_BROWSER_ARGS="$AGENT_BROWSER_ARGS$nl--no-sandbox" ;;
       *) AGENT_BROWSER_ARGS="$AGENT_BROWSER_ARGS,--no-sandbox" ;;
     esac ;;
esac
export AGENT_BROWSER_EXECUTABLE_PATH AGENT_BROWSER_ARGS \
       AGENT_BROWSER_SKILLS_DIR="${AGENT_BROWSER_SKILLS_DIR:-/opt/agent-browser/node_modules/agent-browser/skill-data}" \
       AGENT_BROWSER_NO_VERSION_CHECK="${AGENT_BROWSER_NO_VERSION_CHECK:-1}"
exec /opt/agent-browser/bin/agent-browser "$@"
