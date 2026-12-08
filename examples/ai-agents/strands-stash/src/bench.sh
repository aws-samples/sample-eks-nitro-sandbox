#!/usr/bin/env bash
# Run one arm of the comparison N times, each in a new session with a new mount.
#   bench.sh <baseline|stash-mcp|stash-cli> <big|small> <runs> [first-run-number]
set -euo pipefail
[[ $# -ge 3 ]] || { echo "usage: bench.sh <baseline|stash-mcp|stash-cli> <big|small> <runs> [first-run-number]" >&2; exit 2; }
arm=$1 task=$2 runs=$3 first=${4:-1}
case $arm in baseline | stash-mcp | stash-cli) ;; *) echo "unknown arm: $arm" >&2; exit 2 ;; esac
case $task in big | small) ;; *) echo "unknown task: $task" >&2; exit 2 ;; esac
[[ $runs =~ ^[1-9][0-9]*$ && $first =~ ^[1-9][0-9]*$ ]] || { echo "runs and first must be positive integers" >&2; exit 2; }
out=/stash/results/$task-$arm.jsonl
# A first run of 1 starts the arm's results again; a later first run adds to them.
[[ $first == 1 ]] && : >"$out"
export TICKETING_CALL_LOG=/stash/results/calls.log
for ((i = first; i < first + runs; i++)); do
  mount_seconds=0
  if [[ $arm != baseline ]]; then
    stash delete bench --yes --remove-data >/dev/null 2>&1 || true
    began=$(date +%s.%N)
    stash create bench --config /etc/stash/bench.toml >/dev/null
    until stash status bench | grep -q 'state: ready'; do sleep 0.5; done
    mount_seconds=$(printf '%.1f' "$(echo "$(date +%s.%N) - $began" | bc)")
  fi
  python /opt/sample/src/agent.py --arm "$arm" --task "$task" --config /etc/stash/bench.toml \
    --mount-name bench --session-id "bench-$task-$arm-$i" --mount-seconds "$mount_seconds" >>"$out"
  echo "run $i of $arm on $task done"
done
