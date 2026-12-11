# Build for the node architecture: docker build --platform linux/amd64 .
FROM public.ecr.aws/docker/library/python:3.12-slim-bookworm@sha256:44cf1793efa7c7a476bb0f2cff81443f4a072c90c1cb127e2924933daa3e8c64
RUN apt-get update \
    && apt-get install -y --no-install-recommends ca-certificates curl jq procps bc nodejs npm \
    && apt-get clean
# Claude Code, pinned, for the step that attaches a coding harness to a mount.
RUN npm install -g --no-fund --no-audit @anthropic-ai/claude-code@2.1.337 \
    && npm cache clean --force
# Strands Box Core, pinned to a release and checked against its published hash.
ARG BOX_VERSION=v0.4.0
ARG BOX_SHA256=ae141403e3ec0dfae5c9fdb1b20a0de30da0c4e3bf101f233f0735e2c8c372a6
RUN curl -fsSL -o /tmp/box.tgz "https://github.com/strands-agents/box/releases/download/${BOX_VERSION}/box-${BOX_VERSION}-linux-x86_64.tar.gz" \
    && printf '%s  %s\n' "${BOX_SHA256}" /tmp/box.tgz | sha256sum -c - \
    && mkdir -p /opt/box && tar -C /opt/box -xzf /tmp/box.tgz && rm /tmp/box.tgz
COPY requirements.txt /opt/sample/requirements.txt
RUN pip install --no-cache-dir -r /opt/sample/requirements.txt
COPY src/ /opt/sample/src/
COPY runbooks/ /opt/sample/runbooks/
RUN chmod +x /opt/sample/src/*.sh \
    && useradd --create-home --uid 10001 stash
ENV PYTHONUNBUFFERED=1 PYTHONDONTWRITEBYTECODE=1 PYTHONPATH=/opt/sample/src \
    PATH=/opt/sample/src:$PATH STASH_DATA_ROOT=/stash/data
USER 10001:10001
WORKDIR /opt/sample/src
ENTRYPOINT ["/opt/sample/src/entrypoint.sh"]
