#!/usr/bin/env bash
# Rex's rule for OpenCode runs this to bring a pane back to its conversation. Right after a pod start,
# OpenCode's background service answers "no sessions" for a folder for its first seconds, and
# `opencode --continue` asked then opens a new session. So wait, for at most OPENCODE_RESUME_WAIT seconds
# (45 by default), until the service lists a session for this folder, then run `opencode --continue`.
# A folder with no session (a pane that was never given a prompt) gets plain `opencode` after the wait.
# shortcut: a fixed bound, not a readiness signal, because `opencode service status` says nothing about sessions.
deadline=$((SECONDS + ${OPENCODE_RESUME_WAIT:-45}))
while :; do
  if out="$(timeout 30 opencode session list -n 1 --format json </dev/null 2>/dev/null)" &&
     jq -e 'length > 0' <<<"$out" >/dev/null 2>&1; then
    exec opencode --continue
  fi
  (( SECONDS < deadline )) || exec opencode
  sleep 1
done
