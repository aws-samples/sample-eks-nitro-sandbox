#!/bin/sh
# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
# Clone a fixed repository from a bundle baked into the image, then read it back.
set -eu
git clone --quiet --branch main /opt/fixtures/sample.bundle repo
test "$(git -C repo rev-list --count HEAD)" = "20"
git -C repo log --oneline >/dev/null
