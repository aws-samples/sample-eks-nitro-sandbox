#!/bin/bash
# /opt/rex/shims/claude, first on PATH. Claude Code asks "Do you trust the files in this folder?" in a
# folder it has no trust record for, so this records the trust for the git repository that holds the
# current directory, under /workspace, then replaces itself with the real claude. It works however
# claude is started by name: from a shell, on one line after `git clone x && cd x`, or as the command
# of `rex new <label> --cwd x -- claude`, which Rex starts without a shell. exec leaves no wrapper
# process: the running program is claude, with the parent that started this file.
/opt/rex/rex-trust.sh "$PWD"
# Drop the shims directory from PATH wherever it is (first, last, only, or more than once), then run
# the claude that is left, by its full path.
p=":$PATH:"
while [[ "$p" == *:/opt/rex/shims:* ]]; do p="${p//:\/opt\/rex\/shims:/:}"; done
p="${p#:}"; PATH="${p%:}"
# Only an absolute path that is not this file counts: an empty PATH would search the current directory.
real="$(command -v claude)" && [[ "$real" == /* && ! "$real" -ef "${BASH_SOURCE[0]}" ]] ||
  { echo "claude: not found on PATH without /opt/rex/shims" >&2; exit 127; }
exec "$real" "$@"
