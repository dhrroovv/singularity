#!/usr/bin/env bash
# Step 5: compute. An IAM role for the instance, then one EC2 instance running Docker.
# BILLED HOURLY: t3.micro ~$0.0112/hr + public IPv4 ~$0.005/hr. IAM is free.
# Run teardown.sh at the end of a session.
# Safe to re-run: existing resources are reused; the role's policy is re-applied.
source "$(dirname "$0")/common.sh"

: "${PUBLIC_SUBNET_ID:?Missing from ids.env. Run network.sh first.}"
: "${APP_SG_ID:?Missing from ids.env. Run security-groups.sh first.}"
: "${DB_SECRET_ARN:?Missing from ids.env. Run database.sh first.}"

ROLE=notes-app-ec2-role
POLICY=notes-app-ec2-policy
PROFILE=notes-app-ec2-profile
INSTANCE_NAME=notes-app-ec2
REPO_ARN="arn:aws:ecr:$AWS_REGION:$EXPECTED_ACCOUNT:repository/notes-app"
# AWS publishes the latest Amazon Linux 2023 AMI ID under this public SSM parameter.
AMI_PARAM=/aws/service/ami-amazon-linux-latest/al2023-ami-kernel-default-x86_64
IAM_TAGS=("Key=Name,Value=$ROLE" "Key=Project,Value=$PROJECT_TAG")

# --- IAM role ---------------------------------------------------------------
# Trust policy: WHO may assume the role. Here, only the EC2 service, on behalf
# of an instance the role is attached to. (IAM is global: no region.)
if aws iam get-role --role-name "$ROLE" > /dev/null 2>&1; then
  echo "IAM role already exists: $ROLE"
else
  aws iam create-role --role-name "$ROLE" \
    --description "notes-app EC2: pull from ECR, read the DB secret" \
    --assume-role-policy-document '{
      "Version": "2012-10-17",
      "Statement": [{
        "Effect": "Allow",
        "Principal": {"Service": "ec2.amazonaws.com"},
        "Action": "sts:AssumeRole"
      }]
    }' \
    --tags "${IAM_TAGS[@]}" > /dev/null
  echo "Created IAM role $ROLE"
fi

# Permissions policy: WHAT the role may do. Scoped to our repo and our secret.
# GetAuthorizationToken has no resource-level permissions, so it must be "*".
aws iam put-role-policy --role-name "$ROLE" --policy-name "$POLICY" --policy-document "{
  \"Version\": \"2012-10-17\",
  \"Statement\": [
    {\"Sid\": \"EcrLogin\", \"Effect\": \"Allow\",
     \"Action\": \"ecr:GetAuthorizationToken\", \"Resource\": \"*\"},
    {\"Sid\": \"EcrPull\", \"Effect\": \"Allow\",
     \"Action\": [\"ecr:BatchGetImage\", \"ecr:GetDownloadUrlForLayer\", \"ecr:BatchCheckLayerAvailability\"],
     \"Resource\": \"$REPO_ARN\"},
    {\"Sid\": \"DbSecret\", \"Effect\": \"Allow\",
     \"Action\": \"secretsmanager:GetSecretValue\", \"Resource\": \"$DB_SECRET_ARN\"}
  ]
}"
echo "Applied inline policy $POLICY (ECR pull on notes-app, read the DB secret)"

# --- Instance profile -------------------------------------------------------
# The wrapper EC2 actually attaches. An instance takes a profile, not a role.
if aws iam get-instance-profile --instance-profile-name "$PROFILE" > /dev/null 2>&1; then
  echo "Instance profile already exists: $PROFILE"
else
  aws iam create-instance-profile --instance-profile-name "$PROFILE" \
    --tags "Key=Name,Value=$PROFILE" "Key=Project,Value=$PROJECT_TAG" > /dev/null
  echo "Created instance profile $PROFILE"
fi
in_profile=$(aws iam get-instance-profile --instance-profile-name "$PROFILE" \
  --query "InstanceProfile.Roles[?RoleName=='$ROLE'] | length(@)" --output text)
if [[ "$in_profile" == "0" ]]; then
  aws iam add-role-to-instance-profile --instance-profile-name "$PROFILE" --role-name "$ROLE"
  echo "Added $ROLE to $PROFILE"
fi

# --- EC2 instance -----------------------------------------------------------
INSTANCE_ID=$(aws ec2 describe-instances \
  --filters "Name=tag:Project,Values=$PROJECT_TAG" "Name=tag:Name,Values=$INSTANCE_NAME" \
            "Name=instance-state-name,Values=pending,running,stopping,stopped" \
  --query 'Reservations[0].Instances[0].InstanceId' --output text)

if [[ "$INSTANCE_ID" == "None" ]]; then
  # User data runs once, as root, on first boot. It only installs Docker:
  # pulling and running the app is done by hand over SSH, to learn each step.
  USER_DATA='#!/bin/bash
dnf install -y docker
systemctl enable --now docker
usermod -aG docker ec2-user'

  # IAM is eventually consistent: a brand-new profile can take a few seconds to
  # be visible to EC2, so retry while EC2 says the profile name is invalid.
  for attempt in 1 2 3 4 5 6 7 8 9 10; do
    if out=$(aws ec2 run-instances \
        --image-id "resolve:ssm:$AMI_PARAM" \
        --instance-type t3.micro \
        --subnet-id "$PUBLIC_SUBNET_ID" \
        --security-group-ids "$APP_SG_ID" \
        --associate-public-ip-address \
        --iam-instance-profile "Name=$PROFILE" \
        --metadata-options "HttpTokens=required,HttpPutResponseHopLimit=1,HttpEndpoint=enabled" \
        --user-data "$USER_DATA" \
        --tag-specifications "ResourceType=instance,$(tags "$INSTANCE_NAME")" \
                             "ResourceType=volume,$(tags "$INSTANCE_NAME-root")" \
        --query 'Instances[0].InstanceId' --output text 2>&1); then
      INSTANCE_ID="$out"
      break
    elif [[ "$out" == *iamInstanceProfile* && "$attempt" -lt 10 ]]; then
      echo "Instance profile not visible to EC2 yet (attempt $attempt), retrying in 5s..."
      sleep 5
    else
      echo "$out" >&2
      exit 1
    fi
  done
  echo "Launched $INSTANCE_ID (billing starts now)"
else
  echo "Instance already exists: $INSTANCE_ID"
fi
save_id INSTANCE_ID "$INSTANCE_ID"

echo "Waiting for $INSTANCE_ID to pass status checks (usually 2-3 minutes)..."
aws ec2 wait instance-running --instance-ids "$INSTANCE_ID"
aws ec2 wait instance-status-ok --instance-ids "$INSTANCE_ID"

PUBLIC_IP=$(aws ec2 describe-instances --instance-ids "$INSTANCE_ID" \
  --query 'Reservations[0].Instances[0].PublicIpAddress' --output text)
save_id PUBLIC_IP "$PUBLIC_IP"
echo "Ready: $INSTANCE_ID at $PUBLIC_IP"
echo "SSH:   aws ec2-instance-connect ssh --instance-id $INSTANCE_ID --os-user ec2-user"
