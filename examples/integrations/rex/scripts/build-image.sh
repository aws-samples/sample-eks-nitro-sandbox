#!/usr/bin/env bash
# Build the developer's image from image/ (mise.toml names every tool) and push it to the blueprint's
# ECR repository. The tag is the first 12 hex characters of the SHA-256 of the files in image/, so a
# version change in mise.toml is a new tag and the previous image stays in the repository.
#   ./scripts/build-image.sh            # prints IMAGE=<repository>:<tag> on its last line
# Needs setup.sh to have created the repository, or creates it here with the same marks.
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/common.sh"
load_env
[[ -n "${ACCOUNT_ID:-}" ]] || preflight >/dev/null
require_docker

REGISTRY="$ACCOUNT_ID.dkr.ecr.$AWS_REGION.amazonaws.com"
if aws_exists RepositoryNotFoundException ecr describe-repositories --repository-names "$REPOSITORY" \
    --output json >"$TMP_DIR/repo.json"; then
  arn="$(jq -r '.repositories[0].repositoryArn' "$TMP_DIR/repo.json")"
  require_mark "ECR repository $REPOSITORY" "$(aws ecr list-tags-for-resource --resource-arn "$arn" \
    --query "tags[?Key=='ManagedBy'].Value | [0]" --output text)"
else
  aws ecr create-repository --repository-name "$REPOSITORY" --image-scanning-configuration scanOnPush=true \
    --tags Key=ManagedBy,Value="$SAMPLE" Key=auto-delete,Value=no >/dev/null
  echo "  created ECR repository $REPOSITORY (scan on push)"
fi

TAG="$(cd "$SAMPLE_DIR/image" && find . -type f -print0 | sort -z | xargs -0 sha256sum | sha256sum | cut -c1-12)"
IMAGE="$REGISTRY/$REPOSITORY:$TAG"
if aws_exists ImageNotFoundException ecr describe-images --repository-name "$REPOSITORY" \
    --image-ids imageTag="$TAG" >/dev/null; then
  echo "  $IMAGE is already in the repository"
else
  docker_config="$(mktemp -d "$TMP_DIR/docker.XXXXXX")"
  (
    trap 'rm -rf "$docker_config"' EXIT
    start=$(date +%s)
    DOCKER_BUILDKIT=1 docker build --platform linux/amd64 -t "$IMAGE" "$SAMPLE_DIR/image"
    echo "  built in $(( $(date +%s) - start )) s, $(docker image inspect "$IMAGE" --format '{{.Size}}' | awk '{printf "%.2f GB", $1/1e9}') unpacked"
    aws ecr get-login-password | docker --config "$docker_config" login --username AWS \
      --password-stdin "$REGISTRY" >/dev/null
    docker --config "$docker_config" push "$IMAGE" >/dev/null
  ) || die "the image build or push failed"
  echo "  pushed $IMAGE"
fi
size="$(aws ecr describe-images --repository-name "$REPOSITORY" --image-ids imageTag="$TAG" \
  --query 'imageDetails[0].imageSizeInBytes' --output text)"
awk -v s="$size" 'BEGIN{printf "  compressed size in ECR: %.2f GB\n", s/1e9}'
state_put IMAGE "$IMAGE"
echo "IMAGE=$IMAGE"
