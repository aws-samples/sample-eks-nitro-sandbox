#!/bin/sh
# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
# Compile a small C program at -O2 and run it.
set -eu
cp /opt/fixtures/sum.c .
gcc -O2 -o sum sum.c
./sum | grep -q '^checksum '
