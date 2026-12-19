#!/bin/sh
# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
# Make 20 sequential calls to the in-cluster echo service.
set -eu
i=0
while [ "$i" -lt 20 ]; do
  curl --fail --silent --show-error --max-time 5 --output /dev/null \
    "http://${ECHO_HOST}:${ECHO_PORT}/echo"
  i=$((i + 1))
done
