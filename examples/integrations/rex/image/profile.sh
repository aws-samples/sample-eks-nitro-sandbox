# /etc/profile.d/rex-pod.sh: read by each login shell (every Rex pane, every SSH login).
# /etc/profile resets PATH; put back the tools' directories from the file the entrypoint writes.
[ -r "$HOME/.rex-pod-env" ] && . "$HOME/.rex-pod-env"
# Before each prompt, record Claude Code's trust for a git repository the developer has just cloned or
# created under /workspace, so `claude` there opens straight to its prompt.
case ";${PROMPT_COMMAND:-};" in
  *";/opt/rex/rex-trust.sh \"\$PWD\";"*) ;;
  *) PROMPT_COMMAND="/opt/rex/rex-trust.sh \"\$PWD\"${PROMPT_COMMAND:+;$PROMPT_COMMAND}" ;;
esac
export PROMPT_COMMAND
