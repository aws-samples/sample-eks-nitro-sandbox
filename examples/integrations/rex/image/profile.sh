# /etc/profile.d/rex-pod.sh: read by each login shell (every Rex pane, every SSH login).
# /etc/profile resets PATH; put back the tools' directories from the file the entrypoint writes.
[ -r "$HOME/.rex-pod-env" ] && . "$HOME/.rex-pod-env"
