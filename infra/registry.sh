#!/usr/bin/env bash
# Step 3: the registry. ECR repository with immutable tags.
# Safe to re-run. GitHub Actions builds and pushes the images (phase 2);
# pass --push to also build and push from this machine.
source "$(dirname "$0")/common.sh"

REPO_NAME=notes-app
REPO_ROOT="$(cd "$INFRA_DIR/.." && pwd)"

# --- Repository -------------------------------------------------------------
# A private registry for one image. Free on its own; images cost ~$0.10/GB-month.
if aws ecr describe-repositories --repository-names "$REPO_NAME" > /dev/null 2>&1; then
  echo "ECR repository already exists: $REPO_NAME"
else
  aws ecr create-repository --repository-name "$REPO_NAME" \
    --image-scanning-configuration scanOnPush=true \
    --image-tag-mutability IMMUTABLE \
    --tags "Key=Name,Value=$REPO_NAME" "Key=Project,Value=$PROJECT_TAG" > /dev/null
  echo "Created ECR repository $REPO_NAME (scan on push)"
fi

# Applied on every run, so a repo created earlier becomes immutable too.
aws ecr put-image-tag-mutability --repository-name "$REPO_NAME" \
  --image-tag-mutability IMMUTABLE > /dev/null
echo "Image tags: immutable"

REPO_URI=$(aws ecr describe-repositories --repository-names "$REPO_NAME" \
  --query 'repositories[0].repositoryUri' --output text)
save_id REPO_URI "$REPO_URI"

# Keep only the 5 newest images so old builds can't pile up storage cost.
aws ecr put-lifecycle-policy --repository-name "$REPO_NAME" --lifecycle-policy-text '{
  "rules": [{
    "rulePriority": 1,
    "description": "Keep the 5 newest images",
    "selection": {"tagStatus": "any", "countType": "imageCountMoreThan", "countNumber": 5},
    "action": {"type": "expire"}
  }]
}' > /dev/null
echo "Lifecycle policy: keep 5 newest images"

# --- Build and push (only with --push) --------------------------------------
[[ "${1:-}" == "--push" ]] || exit 0

# Docker logs in with a 12-hour token derived from your IAM identity. The token
# goes through the pipe straight into Docker; it is never printed or saved here.
REGISTRY="${REPO_URI%%/*}"
aws ecr get-login-password | docker login --username AWS --password-stdin "$REGISTRY"

# Tag with the git commit so you can tell exactly which code an image holds.
# "-dirty" means the working tree had uncommitted changes at build time.
TAG=$(git -C "$REPO_ROOT" rev-parse --short HEAD)
if [[ -n "$(git -C "$REPO_ROOT" status --porcelain)" ]]; then
  TAG="$TAG-dirty"
fi

# EC2 t3.micro is x86_64; this Mac is arm64. Without --platform the container
# fails on EC2 with "exec format error".
# --provenance=false: skip the build attestation, so each push is one image in
# ECR instead of an index + image + attestation.
docker buildx build --platform linux/amd64 --provenance=false \
  -t "$REPO_URI:$TAG" \
  --push "$REPO_ROOT"

save_id IMAGE_TAG "$TAG"
echo "Pushed $REPO_URI:$TAG"
