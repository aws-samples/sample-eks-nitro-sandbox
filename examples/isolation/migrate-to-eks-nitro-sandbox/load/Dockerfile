# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
# The load tools image: hey (the HTTP load generator) and stress-ng (the noisy neighbour).
# Both come from the Alpine package repository, pinned to one version each.
FROM public.ecr.aws/docker/library/alpine@sha256:49340b346798875b5592e5d420241f2f9cfba5f47e62ebb1446a1b34734e898f

RUN apk upgrade --no-cache \
    && apk add --no-cache hey=0.1.4-r36 stress-ng=0.18.08-r0 iperf3=3.19.1-r0 fio=3.39-r0 sysbench=1.0.20-r3 \
    && adduser -D -u 10001 -H -s /sbin/nologin runner

USER 10001:10001
HEALTHCHECK NONE
CMD ["sleep", "infinity"]
