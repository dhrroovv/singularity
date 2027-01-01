#!/usr/bin/env bash
# Phase 2, Step 3: let GitHub Actions push to ECR without stored keys.
# OIDC identity provider, one IAM role, and the role ARN as a GitHub variable.
# Safe to re-run: missing resources are created, policies are reapplied.
source "$(dirname "$0")/common.sh"

GITHUB_REPO=dhrroovv/singularity
# The exact "sub" claim GitHub puts in this repo's tokens for runs on main.
# The numbers are the permanent owner and repo IDs.
GITHUB_SUB="repo:dhrroovv@228370600/singularity@1470618568:ref:refs/heads/main"
ISSUER=token.actions.githubusercontent.com
PROVIDER_ARN="arn:aws:iam::$EXPECTED_ACCOUNT:oidc-provider/$ISSUER"
ROLE=notes-app-github-ci
POLICY=notes-app-github-ci-policy
REPO_ARN="arn:aws:ecr:$AWS_REGION:$EXPECTED_ACCOUNT:repository/notes-app"

# --- Identity provider: "tokens signed by GitHub can be verified here" ------
if aws iam get-open-id-connect-provider --open-id-connect-provider-arn "$PROVIDER_ARN" > /dev/null 2>&1; then
  echo "OIDC provider already exists: $ISSUER"
else
  aws iam create-open-id-connect-provider --url "https://$ISSUER" \
    --client-id-list sts.amazonaws.com \
    --tags "Key=Project,Value=$PROJECT_TAG" > /dev/null
  echo "Created OIDC provider $ISSUER"
fi

# --- Role: WHO may assume it (trust policy) ---------------------------------
TRUST="{
  \"Version\": \"2012-10-17\",
  \"Statement\": [{
    \"Effect\": \"Allow\",
    \"Principal\": {\"Federated\": \"$PROVIDER_ARN\"},
    \"Action\": \"sts:AssumeRoleWithWebIdentity\",
    \"Condition\": {\"StringEquals\": {
      \"$ISSUER:aud\": \"sts.amazonaws.com\",
      \"$ISSUER:sub\": \"$GITHUB_SUB\"
    }}
  }]
}"
if aws iam get-role --role-name "$ROLE" > /dev/null 2>&1; then
  aws iam update-assume-role-policy --role-name "$ROLE" --policy-document "$TRUST"
  echo "Updated trust policy on $ROLE"
else
  aws iam create-role --role-name "$ROLE" \
    --description "notes-app CI: GitHub Actions on main pushes to ECR" \
    --assume-role-policy-document "$TRUST" \
    --tags "Key=Project,Value=$PROJECT_TAG" > /dev/null
  echo "Created IAM role $ROLE"
fi

# --- Permissions: WHAT it may do (push to one repository) -------------------
# GetAuthorizationToken (the docker login) does not support a resource ARN.
aws iam put-role-policy --role-name "$ROLE" --policy-name "$POLICY" --policy-document "{
  \"Version\": \"2012-10-17\",
  \"Statement\": [
    {\"Sid\": \"EcrLogin\", \"Effect\": \"Allow\",
     \"Action\": \"ecr:GetAuthorizationToken\", \"Resource\": \"*\"},
    {\"Sid\": \"EcrPush\", \"Effect\": \"Allow\",
     \"Action\": [\"ecr:BatchCheckLayerAvailability\", \"ecr:InitiateLayerUpload\",
                \"ecr:UploadLayerPart\", \"ecr:CompleteLayerUpload\",
                \"ecr:PutImage\", \"ecr:BatchGetImage\"],
     \"Resource\": \"$REPO_ARN\"}
  ]
}"
echo "Applied inline policy $POLICY (push to notes-app only)"

# --- Tell the workflow which role to assume ---------------------------------
ROLE_ARN=$(aws iam get-role --role-name "$ROLE" --query Role.Arn --output text)
save_id CI_ROLE_ARN "$ROLE_ARN"
# A variable, not a secret: knowing an ARN does not let anyone assume the role.
gh variable set AWS_ROLE_ARN --repo "$GITHUB_REPO" --body "$ROLE_ARN"
echo "Set GitHub variable AWS_ROLE_ARN=$ROLE_ARN"
