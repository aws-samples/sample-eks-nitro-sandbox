#!/bin/bash
# /opt/rex/shims/claude, first on PATH. Claude Code asks "Do you trust the files in this folder?" in a
# folder it has no trust record for, so this records the trust for the git repository that holds the
# current directory, under /workspace, then replaces itself with the real claude. It works however
# claude is started by name: from a shell, on one line after `git clone x && cd x`, or as the command
# of `rex new <label> --cwd x -- claude`, which Rex starts without a shell. exec leaves no wrapper
# process: the running program is claude, with the parent that started this file.
/opt/rex/rex-trust.sh "$PWD"
PATH="${PATH//\/opt\/rex\/shims:/}"
exec claude "$@"
