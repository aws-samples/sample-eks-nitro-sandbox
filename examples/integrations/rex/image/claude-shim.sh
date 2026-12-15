#!/bin/bash
# /opt/rex/shims/claude and /opt/rex/shims/kiro-cli (a link to this file), first on PATH. Claude Code
# asks "Do you trust the files in this folder?" and Kiro CLI asks "Trust this workspace?" in a folder
# they have no trust record for, so this records the trust for the current directory (Claude Code: the
# git repository that holds it, under /workspace), then replaces itself with the real program. It works
# however the program is started by name: from a shell, on one line after `git clone x && cd x`, or as
# the command of `rex new <label> --cwd x -- claude`, which Rex starts without a shell. exec leaves no
# wrapper process: the running program is the real one, with the parent that started this file.
tool="${BASH_SOURCE[0]##*/}"
case "$tool" in
  kiro-cli) /opt/rex/rex-trust.sh --kiro "$PWD" ;;
  *) tool=claude; /opt/rex/rex-trust.sh "$PWD" ;;
esac
# Drop the shims directory from PATH wherever it is (first, last, only, or more than once), then run
# the program that is left, by its full path.
p=":$PATH:"
while [[ "$p" == *:/opt/rex/shims:* ]]; do p="${p//:\/opt\/rex\/shims:/:}"; done
p="${p#:}"; PATH="${p%:}"
# Only an absolute path that is not this file counts: an empty PATH would search the current directory.
real="$(command -v "$tool")" && [[ "$real" == /* && ! "$real" -ef "${BASH_SOURCE[0]}" ]] ||
  { echo "$tool: not found on PATH without /opt/rex/shims" >&2; exit 127; }
exec "$real" "$@"
