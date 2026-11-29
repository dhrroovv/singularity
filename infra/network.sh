#!/usr/bin/env bash
# Step 2: the network. VPC, subnets, internet gateway, route tables.
# Safe to re-run: each resource is looked up by its tags before it is created.
source "$(dirname "$0")/common.sh"

# --- VPC --------------------------------------------------------------------
# A private network (10.0.0.0/16, ~65k addresses). Free.
VPC_ID=$(aws ec2 describe-vpcs \
  --filters "Name=tag:Project,Values=$PROJECT_TAG" "Name=tag:Name,Values=notes-app-vpc" \
  --query 'Vpcs[0].VpcId' --output text)

if [[ "$VPC_ID" == "None" ]]; then
  VPC_ID=$(aws ec2 create-vpc \
    --cidr-block 10.0.0.0/16 \
    --tag-specifications "ResourceType=vpc,$(tags notes-app-vpc)" \
    --query 'Vpc.VpcId' --output text)
  aws ec2 wait vpc-available --vpc-ids "$VPC_ID"
  echo "Created VPC $VPC_ID"
else
  echo "VPC already exists: $VPC_ID"
fi

# DNS resolution is on by default; hostnames give instances a public DNS name.
aws ec2 modify-vpc-attribute --vpc-id "$VPC_ID" --enable-dns-hostnames '{"Value":true}'
save_id VPC_ID "$VPC_ID"

# --- Subnets ----------------------------------------------------------------
# Slices of the VPC's range, each pinned to one Availability Zone. Free.
# "Public" vs "private" is not a subnet setting: it comes from the route table
# the subnet uses (set up in the next section).
# RDS needs a subnet group spanning two AZs, hence two private subnets.

# ensure_subnet NAME CIDR AZ: print the subnet ID, creating the subnet if needed.
ensure_subnet() {
  local id
  id=$(aws ec2 describe-subnets \
    --filters "Name=vpc-id,Values=$VPC_ID" "Name=tag:Name,Values=$1" \
    --query 'Subnets[0].SubnetId' --output text)
  if [[ "$id" == "None" ]]; then
    id=$(aws ec2 create-subnet \
      --vpc-id "$VPC_ID" --cidr-block "$2" --availability-zone "$3" \
      --tag-specifications "ResourceType=subnet,$(tags "$1")" \
      --query 'Subnet.SubnetId' --output text)
    echo "Created subnet $1 ($2, $3): $id" >&2
  else
    echo "Subnet $1 already exists: $id" >&2
  fi
  echo "$id"
}

save_id PUBLIC_SUBNET_ID    "$(ensure_subnet notes-app-public    10.0.1.0/24 ap-south-1a)"
save_id PRIVATE_SUBNET_A_ID "$(ensure_subnet notes-app-private-a 10.0.2.0/24 ap-south-1a)"
save_id PRIVATE_SUBNET_B_ID "$(ensure_subnet notes-app-private-b 10.0.3.0/24 ap-south-1b)"
aws ec2 wait subnet-available --subnet-ids "$PUBLIC_SUBNET_ID" "$PRIVATE_SUBNET_A_ID" "$PRIVATE_SUBNET_B_ID"

# --- Internet gateway -------------------------------------------------------
# The VPC's door to the internet. Free. One per VPC. Attaching it alone changes
# nothing: traffic only uses it once a route table points 0.0.0.0/0 at it.
IGW_ID=$(aws ec2 describe-internet-gateways \
  --filters "Name=tag:Project,Values=$PROJECT_TAG" "Name=tag:Name,Values=notes-app-igw" \
  --query 'InternetGateways[0].InternetGatewayId' --output text)

if [[ "$IGW_ID" == "None" ]]; then
  IGW_ID=$(aws ec2 create-internet-gateway \
    --tag-specifications "ResourceType=internet-gateway,$(tags notes-app-igw)" \
    --query 'InternetGateway.InternetGatewayId' --output text)
  echo "Created internet gateway $IGW_ID"
else
  echo "Internet gateway already exists: $IGW_ID"
fi
save_id IGW_ID "$IGW_ID"

attached_vpc=$(aws ec2 describe-internet-gateways --internet-gateway-ids "$IGW_ID" \
  --query 'InternetGateways[0].Attachments[0].VpcId' --output text)
if [[ "$attached_vpc" == "None" ]]; then
  aws ec2 attach-internet-gateway --internet-gateway-id "$IGW_ID" --vpc-id "$VPC_ID"
  echo "Attached $IGW_ID to $VPC_ID"
elif [[ "$attached_vpc" != "$VPC_ID" ]]; then
  echo "$IGW_ID is attached to another VPC ($attached_vpc). Stopping." >&2
  exit 1
fi

# --- Route tables -----------------------------------------------------------
# A route table decides where a subnet's traffic goes. Free.
# Every table gets "10.0.0.0/16 -> local" automatically (traffic inside the VPC).
# Public:  + "0.0.0.0/0 -> IGW". This is what makes a subnet public.
# Private: local only. No way out to the internet, and no way in.

# ensure_route_table NAME: print the route table ID, creating it if needed.
ensure_route_table() {
  local id
  id=$(aws ec2 describe-route-tables \
    --filters "Name=vpc-id,Values=$VPC_ID" "Name=tag:Name,Values=$1" \
    --query 'RouteTables[0].RouteTableId' --output text)
  if [[ "$id" == "None" ]]; then
    id=$(aws ec2 create-route-table --vpc-id "$VPC_ID" \
      --tag-specifications "ResourceType=route-table,$(tags "$1")" \
      --query 'RouteTable.RouteTableId' --output text)
    echo "Created route table $1: $id" >&2
  else
    echo "Route table $1 already exists: $id" >&2
  fi
  echo "$id"
}

# associate RT_ID SUBNET_ID: attach the subnet to this table (moves it off any other).
associate() {
  local current assoc
  current=$(aws ec2 describe-route-tables \
    --filters "Name=association.subnet-id,Values=$2" \
    --query 'RouteTables[0].[RouteTableId, Associations[?SubnetId==`'"$2"'`].RouteTableAssociationId | [0]]' \
    --output text)
  read -r cur_rt assoc <<< "$current"
  if [[ "$cur_rt" == "$1" ]]; then
    echo "$2 already uses $1"
  elif [[ "$cur_rt" == "None" ]]; then
    aws ec2 associate-route-table --route-table-id "$1" --subnet-id "$2" > /dev/null
    echo "Associated $2 with $1"
  else
    aws ec2 replace-route-table-association --association-id "$assoc" --route-table-id "$1" > /dev/null
    echo "Moved $2 from $cur_rt to $1"
  fi
}

save_id PUBLIC_RT_ID  "$(ensure_route_table notes-app-public-rt)"
save_id PRIVATE_RT_ID "$(ensure_route_table notes-app-private-rt)"

igw_route=$(aws ec2 describe-route-tables --route-table-ids "$PUBLIC_RT_ID" \
  --query "RouteTables[0].Routes[?DestinationCidrBlock=='0.0.0.0/0'].GatewayId | [0]" --output text)
if [[ "$igw_route" == "None" ]]; then
  aws ec2 create-route --route-table-id "$PUBLIC_RT_ID" \
    --destination-cidr-block 0.0.0.0/0 --gateway-id "$IGW_ID" > /dev/null
  echo "Added 0.0.0.0/0 -> $IGW_ID to $PUBLIC_RT_ID"
elif [[ "$igw_route" != "$IGW_ID" ]]; then
  aws ec2 replace-route --route-table-id "$PUBLIC_RT_ID" \
    --destination-cidr-block 0.0.0.0/0 --gateway-id "$IGW_ID"
  echo "Pointed 0.0.0.0/0 at $IGW_ID (was $igw_route)"
fi

associate "$PUBLIC_RT_ID"  "$PUBLIC_SUBNET_ID"
associate "$PRIVATE_RT_ID" "$PRIVATE_SUBNET_A_ID"
associate "$PRIVATE_RT_ID" "$PRIVATE_SUBNET_B_ID"
