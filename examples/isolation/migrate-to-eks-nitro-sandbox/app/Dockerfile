# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
# The tool-runner image: the API, the echo service and the fixed inputs the five scripts use.
# Everything the scripts read is baked in, so a run needs no external network.
# Both stages use the same base image, pinned by digest.

# --- stage 1: the fixed inputs (git bundle and wheel cache)
FROM public.ecr.aws/docker/library/python@sha256:168d3a5d10f2152f8e8d77b6843ac82c22a846cfefeef7afdf9aa630404e82a7 AS fixtures
RUN apt-get update && apt-get install -y --no-install-recommends git=1:2.47.3-0+deb13u1 \
    && rm -rf /var/lib/apt/lists/*
COPY fixtures/make-bundle.sh /tmp/make-bundle.sh
COPY fixtures/requirements-wheels.txt /opt/wheels/requirements.txt
RUN mkdir -p /opt/fixtures && sh /tmp/make-bundle.sh /opt/fixtures/sample.bundle
RUN pip download --quiet --no-cache-dir --disable-pip-version-check \
    --only-binary=:all: -d /opt/wheels -r /opt/wheels/requirements.txt

# --- stage 2: the runtime image
FROM public.ecr.aws/docker/library/python@sha256:168d3a5d10f2152f8e8d77b6843ac82c22a846cfefeef7afdf9aa630404e82a7
# gcc and libc6-dev for small-build, git for git-clone, curl for http-call. The versions are the
# ones in the Debian archive on the build date. When a build says a version is gone, update them.
RUN apt-get update \
    && apt-get upgrade -y --no-install-recommends \
    && apt-get install -y --no-install-recommends gcc=4:14.2.0-1 libc6-dev=2.41-12+deb13u6 \
       git=1:2.47.3-0+deb13u1 curl=8.14.1-2+deb13u7 \
    && rm -rf /var/lib/apt/lists/*
# The app has no Python dependencies. pip is upgraded because its vendored libraries carry
# advisories. setuptools and wheel are not needed at run time, so they are removed, with the
# setuptools wheel that ensurepip carries.
RUN pip install --no-cache-dir --disable-pip-version-check --upgrade pip==26.3 \
    && pip uninstall -y setuptools wheel \
    && rm -f /usr/local/lib/python3*/ensurepip/_bundled/setuptools-*.whl
COPY --from=fixtures /opt/fixtures /opt/fixtures
COPY --from=fixtures /opt/wheels /opt/wheels
COPY fixtures/sum.c /opt/fixtures/sum.c
COPY server.py echo.py /app/
COPY scripts /app/scripts
# /work is where every script runs. The pods mount an emptyDir there, so the root file
# system can be read-only.
RUN useradd --uid 10001 --no-create-home --shell /usr/sbin/nologin runner \
    && mkdir /work && chown 10001:10001 /work
USER 10001:10001
WORKDIR /work
EXPOSE 8080
HEALTHCHECK NONE
CMD ["python3", "/app/server.py"]
