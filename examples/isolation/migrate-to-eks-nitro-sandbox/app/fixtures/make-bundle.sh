#!/bin/sh
# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
# Build the fixed git repository for the git-clone script: 20 commits, 300 small files.
# The dates and identity are fixed so the bundle has the same content on every build.
set -eu
out="$1"
d="$(mktemp -d)"
cd "$d"
git init --quiet -b main repo
cd repo
git config user.name "tool-runner"
git config user.email "tool-runner@example.invalid"
export GIT_AUTHOR_DATE="2026-01-01T00:00:00Z" GIT_COMMITTER_DATE="2026-01-01T00:00:00Z"
c=1
while [ "$c" -le 20 ]; do
  f=1
  while [ "$f" -le 15 ]; do
    n=$(( (c - 1) * 15 + f ))
    mkdir -p "dir$((n % 10))"
    i=0
    : > "dir$((n % 10))/file$n.txt"
    while [ "$i" -lt 60 ]; do
      echo "line $i of file $n" >> "dir$((n % 10))/file$n.txt"
      i=$((i + 1))
    done
    f=$((f + 1))
  done
  git add -A
  git commit --quiet -m "commit $c"
  c=$((c + 1))
done
git bundle create --quiet "$out" main
