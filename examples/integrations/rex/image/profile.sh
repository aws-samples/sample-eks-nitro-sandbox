# /etc/profile.d/rex-pod.sh: read by each login shell (every Rex pane, every SSH login).
# /etc/profile resets PATH; put back the tools' directories from the file the entrypoint writes.
[ -r "$HOME/.rex-pod-env" ] && . "$HOME/.rex-pod-env"
# Open in /workspace, the folder that is on S3 Files and where Claude Code's trust is recorded, not in the
# empty local HOME. Only a shell that starts in HOME moves: `rex new --cwd DIR` and any other folder the
# shell was started in are left alone. Rex runs a pane's command through this login shell, so this covers
# a bare `rex new` and `rex new -- claude` alike.
[ "$PWD" = "$HOME" ] && [ -d /workspace ] && cd /workspace
