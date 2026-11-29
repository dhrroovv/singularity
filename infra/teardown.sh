#!/usr/bin/env bash
# Delete everything the infra scripts created, in reverse dependency order.
# New resources get their delete step added ABOVE the ones they depend on.
source "$(dirname "$0")/common.sh"

# --- ECR repository (--force also deletes the images in it) -----------------
if aws ecr describe-repositories --repository-names notes-app > /dev/null 2>&1; then
  aws ecr delete-repository --repository-name notes-app --force > /dev/null
  forget_id REPO_URI
  forget_id IMAGE_TAG
  echo "Deleted ECR repository notes-app and its images"
fi

# --- Route tables (disassociate subnets, then delete) -----------------------
# Deleting a table also deletes its routes, including 0.0.0.0/0 -> IGW.
for key in PUBLIC_RT_ID PRIVATE_RT_ID; do
  id="${!key:-}"
  if [[ -n "$id" ]]; then
    for assoc in $(aws ec2 describe-route-tables --route-table-ids "$id"         --query 'RouteTables[0].Associations[?!Main].RouteTableAssociationId' --output text); do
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
