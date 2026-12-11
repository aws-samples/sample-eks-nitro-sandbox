#!/usr/bin/env bash
# Start the Stash daemon, which restores the mounts kept in the data root, then wait.
set -euo pipefail
mkdir -p "$STASH_DATA_ROOT" "$HOME" /stash/results
stash daemon start
exec sleep infinity
