# Shared settings for the infra scripts. Sourced, not run directly.
set -euo pipefail

export AWS_PROFILE=personal-acc
export AWS_REGION=ap-south-1
export AWS_PAGER=""

EXPECTED_ACCOUNT=697092704408
PROJECT_TAG=notes-app
INFRA_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
IDS_FILE="$INFRA_DIR/ids.env"

# Refuse to run against any account other than the project account.
account=$(aws sts get-caller-identity --query Account --output text)
if [[ "$account" != "$EXPECTED_ACCOUNT" ]]; then
  echo "Wrong AWS account: $account (expected $EXPECTED_ACCOUNT). Stopping." >&2
  exit 1
fi
echo "Account $account, region $AWS_REGION"

touch "$IDS_FILE"
# shellcheck source=/dev/null
source "$IDS_FILE"

# save_id KEY VALUE: write or replace KEY=VALUE in ids.env.
save_id() {
  grep -v "^$1=" "$IDS_FILE" > "$IDS_FILE.tmp" || true
  echo "$1=$2" >> "$IDS_FILE.tmp"
  mv "$IDS_FILE.tmp" "$IDS_FILE"
  export "$1=$2"
}

# forget_id KEY: remove KEY from ids.env.
forget_id() {
  grep -v "^$1=" "$IDS_FILE" > "$IDS_FILE.tmp" || true
  mv "$IDS_FILE.tmp" "$IDS_FILE"
}

# tags NAME: tag spec value for --tag-specifications.
tags() {
  echo "Tags=[{Key=Name,Value=$1},{Key=Project,Value=$PROJECT_TAG}]"
}
