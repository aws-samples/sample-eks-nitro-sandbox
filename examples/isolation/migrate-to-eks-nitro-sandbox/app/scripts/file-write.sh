#!/bin/sh
# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
# Write 64 MiB in 1 MiB blocks to the work volume and fsync before dd exits.
set -eu
dd if=/dev/zero of=data.bin bs=1M count=64 conv=fsync status=none
test "$(wc -c < data.bin)" = "67108864"
