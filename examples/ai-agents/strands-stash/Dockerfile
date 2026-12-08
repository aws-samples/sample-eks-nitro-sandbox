# Build for the node architecture: docker build --platform linux/amd64 .
FROM public.ecr.aws/docker/library/python:3.12-slim-bookworm@sha256:44cf1793efa7c7a476bb0f2cff81443f4a072c90c1cb127e2924933daa3e8c64
RUN apt-get update \
    && apt-get install -y --no-install-recommends ca-certificates jq procps bc \
    && apt-get clean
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
