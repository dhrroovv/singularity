#!/usr/bin/env bash
# Delete everything the infra scripts created, in reverse dependency order.
# New resources get their delete step added ABOVE the ones they depend on.
source "$(dirname "$0")/common.sh"

# --- EC2 instance (first: it bills hourly, and its interface holds app-sg) --
# Found by tag, so a lost ids.env can't leave a running instance behind.
instances=$(aws ec2 describe-instances \
  --filters "Name=tag:Project,Values=$PROJECT_TAG" \
            "Name=instance-state-name,Values=pending,running,stopping,stopped" \
  --query 'Reservations[].Instances[].InstanceId' --output text)
if [[ -n "$instances" ]]; then
  # shellcheck disable=SC2086  # word-splitting the ID list is intended
  aws ec2 terminate-instances --instance-ids $instances > /dev/null
  echo "Terminating $instances (usually 1-2 minutes)..."
  # shellcheck disable=SC2086
  aws ec2 wait instance-terminated --instance-ids $instances
  echo "Terminated $instances (its root volume and public IP go with it)"
fi
forget_id INSTANCE_ID; forget_id PUBLIC_IP

# --- IAM (after the instance: a running instance may still use the profile) -
# Order: role out of profile, delete profile, delete inline policy, delete role.
if aws iam get-instance-profile --instance-profile-name notes-app-ec2-profile > /dev/null 2>&1; then
  aws iam remove-role-from-instance-profile --instance-profile-name notes-app-ec2-profile \
    --role-name notes-app-ec2-role 2> /dev/null || true
  aws iam delete-instance-profile --instance-profile-name notes-app-ec2-profile
  echo "Deleted instance profile notes-app-ec2-profile"
fi
if aws iam get-role --role-name notes-app-ec2-role > /dev/null 2>&1; then
  aws iam delete-role-policy --role-name notes-app-ec2-role \
    --policy-name notes-app-ec2-policy 2> /dev/null || true
  aws iam delete-role --role-name notes-app-ec2-role
  echo "Deleted IAM role notes-app-ec2-role"
fi

# --- RDS (first: it bills hourly, and its interface holds db-sg and subnets) -
if aws rds describe-db-instances --db-instance-identifier notes-app-db > /dev/null 2>&1; then
  aws rds delete-db-instance --db-instance-identifier notes-app-db \
    --skip-final-snapshot --delete-automated-backups > /dev/null
  echo "Deleting RDS notes-app-db (usually 5-10 minutes)..."
  aws rds wait db-instance-deleted --db-instance-identifier notes-app-db
  echo "Deleted RDS notes-app-db (its managed password secret goes with it)"
fi
forget_id DB_ENDPOINT; forget_id DB_PORT; forget_id DB_SECRET_ARN
if aws rds describe-db-subnet-groups --db-subnet-group-name notes-app-db-subnets > /dev/null 2>&1; then
  aws rds delete-db-subnet-group --db-subnet-group-name notes-app-db-subnets
  echo "Deleted DB subnet group notes-app-db-subnets"
fi

# --- CI access (role first: its trust policy references the provider) -------
if aws iam get-role --role-name notes-app-github-ci > /dev/null 2>&1; then
  aws iam delete-role-policy --role-name notes-app-github-ci \
    --policy-name notes-app-github-ci-policy 2> /dev/null || true
  aws iam delete-role --role-name notes-app-github-ci
  echo "Deleted IAM role notes-app-github-ci"
fi
forget_id CI_ROLE_ARN
provider="arn:aws:iam::$EXPECTED_ACCOUNT:oidc-provider/token.actions.githubusercontent.com"
if aws iam get-open-id-connect-provider --open-id-connect-provider-arn "$provider" > /dev/null 2>&1; then
  aws iam delete-open-id-connect-provider --open-id-connect-provider-arn "$provider"
  echo "Deleted GitHub OIDC provider"
fi
gh variable delete AWS_ROLE_ARN --repo dhrroovv/singularity 2> /dev/null || true

# --- ECR repository (--force also deletes the images in it) -----------------
if aws ecr describe-repositories --repository-names notes-app > /dev/null 2>&1; then
  aws ecr delete-repository --repository-name notes-app --force > /dev/null
  forget_id REPO_URI
  forget_id IMAGE_TAG
  echo "Deleted ECR repository notes-app and its images"
fi

# --- Security groups (db-sg first: its rule references app-sg) --------------
for key in DB_SG_ID APP_SG_ID; do
  id="${!key:-}"
  if [[ -n "$id" ]]; then
    aws ec2 delete-security-group --group-id "$id"
    forget_id "$key"
    echo "Deleted security group $id"
  fi
done

# --- Route tables (disassociate subnets, then delete) -----------------------
# Deleting a table also deletes its routes, including 0.0.0.0/0 -> IGW.
for key in PUBLIC_RT_ID PRIVATE_RT_ID; do
  id="${!key:-}"
  if [[ -n "$id" ]]; then
    for assoc in $(aws ec2 describe-route-tables --route-table-ids "$id" \
        --query 'RouteTables[0].Associations[?!Main].RouteTableAssociationId' --output text); do
      aws ec2 disassociate-route-table --association-id "$assoc"
    done
    aws ec2 delete-route-table --route-table-id "$id"
    forget_id "$key"
    echo "Deleted route table $id"
  fi
done

# --- Internet gateway (detach before delete) --------------------------------
if [[ -n "${IGW_ID:-}" ]]; then
  if [[ -n "${VPC_ID:-}" ]]; then
    aws ec2 detach-internet-gateway --internet-gateway-id "$IGW_ID" --vpc-id "$VPC_ID" || true
  fi
  aws ec2 delete-internet-gateway --internet-gateway-id "$IGW_ID"
  forget_id IGW_ID
  echo "Deleted internet gateway $IGW_ID"
fi

# --- Subnets ----------------------------------------------------------------
for key in PUBLIC_SUBNET_ID PRIVATE_SUBNET_A_ID PRIVATE_SUBNET_B_ID; do
  id="${!key:-}"
  if [[ -n "$id" ]]; then
    aws ec2 delete-subnet --subnet-id "$id"
    forget_id "$key"
    echo "Deleted subnet $id"
  fi
done

# --- VPC (last: everything else lives inside it) ----------------------------
if [[ -n "${VPC_ID:-}" ]]; then
  aws ec2 delete-vpc --vpc-id "$VPC_ID"
  forget_id VPC_ID
  echo "Deleted VPC $VPC_ID"
fi

# Anything still tagged with the project means something was missed.
leftover=$(aws resourcegroupstaggingapi get-resources \
  --tag-filters "Key=Project,Values=$PROJECT_TAG" \
  --query 'ResourceTagMappingList[].ResourceARN' --output text)
if [[ -n "$leftover" ]]; then
  echo "Still tagged Project=$PROJECT_TAG (may take a minute to clear):"
  echo "$leftover"
fi
