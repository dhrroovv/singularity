#!/usr/bin/env bash
# Step 4b: the database. RDS Postgres 16 in the private subnets, behind db-sg.
# BILLED HOURLY (~$0.03/hr in ap-south-1). Run teardown.sh at the end of a session.
# Safe to re-run: existing resources are reused.
source "$(dirname "$0")/common.sh"

: "${PRIVATE_SUBNET_A_ID:?Missing from ids.env. Run network.sh first.}"
: "${PRIVATE_SUBNET_B_ID:?Missing from ids.env. Run network.sh first.}"
: "${DB_SG_ID:?Missing from ids.env. Run security-groups.sh first.}"

DB_ID=notes-app-db
SUBNET_GROUP=notes-app-db-subnets

# --- DB subnet group --------------------------------------------------------
# The subnets RDS may place the database in. Must span two AZs. Free.
if aws rds describe-db-subnet-groups --db-subnet-group-name "$SUBNET_GROUP" > /dev/null 2>&1; then
  echo "DB subnet group already exists: $SUBNET_GROUP"
else
  aws rds create-db-subnet-group \
    --db-subnet-group-name "$SUBNET_GROUP" \
    --db-subnet-group-description "notes-app private subnets" \
    --subnet-ids "$PRIVATE_SUBNET_A_ID" "$PRIVATE_SUBNET_B_ID" \
    --tags "Key=Name,Value=$SUBNET_GROUP" "Key=Project,Value=$PROJECT_TAG" > /dev/null
  echo "Created DB subnet group $SUBNET_GROUP"
fi

# --- DB instance ------------------------------------------------------------
# --manage-master-user-password: RDS generates the password and keeps it in
# Secrets Manager. It never passes through this script or your terminal.
if aws rds describe-db-instances --db-instance-identifier "$DB_ID" > /dev/null 2>&1; then
  echo "DB instance already exists: $DB_ID"
else
  aws rds create-db-instance \
    --db-instance-identifier "$DB_ID" \
    --engine postgres --engine-version 16 \
    --db-instance-class db.t3.micro \
    --allocated-storage 20 --storage-type gp3 --storage-encrypted \
    --db-name notes \
    --master-username notes --manage-master-user-password \
    --db-subnet-group-name "$SUBNET_GROUP" \
    --vpc-security-group-ids "$DB_SG_ID" \
    --no-publicly-accessible \
    --backup-retention-period 0 \
    --no-multi-az --no-deletion-protection \
    --tags "Key=Name,Value=$DB_ID" "Key=Project,Value=$PROJECT_TAG" > /dev/null
  echo "Creating DB instance $DB_ID (billing starts now)"
fi

echo "Waiting for $DB_ID to become available (usually 5-10 minutes)..."
aws rds wait db-instance-available --db-instance-identifier "$DB_ID"

read -r endpoint port secret_arn < <(aws rds describe-db-instances --db-instance-identifier "$DB_ID" \
  --query 'DBInstances[0].[Endpoint.Address, Endpoint.Port, MasterUserSecret.SecretArn]' --output text)
save_id DB_ENDPOINT "$endpoint"
save_id DB_PORT "$port"
save_id DB_SECRET_ARN "$secret_arn"
echo "Available: $endpoint:$port"
echo "Password secret (ARN only, not the value): $secret_arn"
