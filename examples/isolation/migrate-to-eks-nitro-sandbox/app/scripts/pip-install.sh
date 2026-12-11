#!/bin/sh
# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
# Install a fixed set of packages from the wheel cache baked into the image. No network.
set -eu
pip install --quiet --no-index --find-links /opt/wheels --no-cache-dir \
  --disable-pip-version-check --target ./site -r /opt/wheels/requirements.txt
test -d site/requests
