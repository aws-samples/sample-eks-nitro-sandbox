#!/bin/sh
# /opt/rex/pw-mcp: the command every coding CLI runs for its `playwright` MCP server. @playwright/mcp looks
# for a full Chromium build unless it is given a path, and the image has only the headless shell
# (`playwright install --only-shell`), so the path is passed here.
PATH="$PATH:/opt/mise/shims"   # node, for a CLI whose MCP child process has a bare PATH
shell="$(ls -d "${PLAYWRIGHT_BROWSERS_PATH:-/opt/ms-playwright}"/chromium_headless_shell-*/chrome-headless-shell-linux*/chrome-headless-shell | tail -1)"
[ -x "$shell" ] || { echo "pw-mcp: no Chromium headless shell under ${PLAYWRIGHT_BROWSERS_PATH:-/opt/ms-playwright}" >&2; exit 1; }
exec node /opt/playwright-mcp/node_modules/@playwright/mcp/cli.js --browser chromium \
  --executable-path "$shell" --headless --isolated "$@"
