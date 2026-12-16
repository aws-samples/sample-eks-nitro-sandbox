#!/bin/sh
# /usr/local/bin/playwright-cli: the Playwright CLI the playwright-cli skill tells a coding CLI to run.
# Like /opt/rex/pw-mcp, it is given the image's headless shell, because the CLI otherwise looks for a Google
# Chrome that the image does not have, and it runs headless. A value the caller already set wins.
PATH="$PATH:/opt/mise/shims"   # node, for a caller with a bare PATH
shell="$(ls -d "${PLAYWRIGHT_BROWSERS_PATH:-/opt/ms-playwright}"/chromium_headless_shell-*/chrome-headless-shell-linux*/chrome-headless-shell | tail -1)"
[ -x "$shell" ] || { echo "playwright-cli: no Chromium headless shell under ${PLAYWRIGHT_BROWSERS_PATH:-/opt/ms-playwright}" >&2; exit 1; }
export PLAYWRIGHT_MCP_BROWSER="${PLAYWRIGHT_MCP_BROWSER:-chromium}" \
       PLAYWRIGHT_MCP_EXECUTABLE_PATH="${PLAYWRIGHT_MCP_EXECUTABLE_PATH:-$shell}" \
       PLAYWRIGHT_MCP_HEADLESS="${PLAYWRIGHT_MCP_HEADLESS:-1}"
exec node /opt/playwright-cli/node_modules/@playwright/cli/playwright-cli.js "$@"
