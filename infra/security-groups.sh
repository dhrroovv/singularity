#!/usr/bin/env bash
# Step 4a: security groups. Firewalls attached to each network interface. Free.
# app-sg: 8000 (API) and 22 (SSH) from your current public IP only.
# db-sg:  5432 (Postgres) only from interfaces that carry app-sg.
# Safe to re-run. Re-running also moves the "your IP" rules if your IP changed.
source "$(dirname "$0")/common.sh"

: "${VPC_ID:?VPC_ID missing from ids.env. Run network.sh first.}"

# ensure_sg NAME DESCRIPTION: print the group ID, creating the group if needed.
ensure_sg() {
  local id
  id=$(aws ec2 describe-security-groups \
    --filters "Name=vpc-id,Values=$VPC_ID" "Name=group-name,Values=$1" \
    --query 'SecurityGroups[0].GroupId' --output text)
  if [[ "$id" == "None" ]]; then
    id=$(aws ec2 create-security-group --vpc-id "$VPC_ID" \
      --group-name "$1" --description "$2" \
      --tag-specifications "ResourceType=security-group,$(tags "$1")" \
      --query 'GroupId' --output text)
    echo "Created security group $1: $id" >&2
  else
    echo "Security group $1 already exists: $id" >&2
  fi
  echo "$id"
}

save_id APP_SG_ID "$(ensure_sg notes-app-app-sg "notes-app EC2: API and SSH from my IP")"
save_id DB_SG_ID  "$(ensure_sg notes-app-db-sg  "notes-app RDS: Postgres from app-sg only")"

# --- app-sg: your IP only ---------------------------------------------------
MY_CIDR="$(curl -s --max-time 5 https://checkip.amazonaws.com | tr -d '[:space:]')/32"
if [[ ! "$MY_CIDR" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+/32$ ]]; then
  echo "Could not work out your public IP (got '$MY_CIDR'). Stopping." >&2
  exit 1
fi
echo "Your public IP: $MY_CIDR"

# allow_my_ip PORT LABEL: keep exactly one rule for PORT, from MY_CIDR.
# Rules for PORT from any other IP (your old IP) are removed.
allow_my_ip() {
  local found=no rule_id cidr
  while read -r rule_id cidr; do
    [[ -z "$rule_id" ]] && continue
    if [[ "$cidr" == "$MY_CIDR" ]]; then
      found=yes
    else
      aws ec2 revoke-security-group-ingress --group-id "$APP_SG_ID" \
        --security-group-rule-ids "$rule_id" > /dev/null
      echo "Removed port $1 rule for old IP $cidr"
    fi
  done < <(aws ec2 describe-security-group-rules \
    --filters "Name=group-id,Values=$APP_SG_ID" \
    --query "SecurityGroupRules[?!IsEgress && FromPort==\`$1\` && CidrIpv4!=null].[SecurityGroupRuleId,CidrIpv4]" \
    --output text)

  if [[ "$found" == "no" ]]; then
    aws ec2 authorize-security-group-ingress --group-id "$APP_SG_ID" \
      --ip-permissions "IpProtocol=tcp,FromPort=$1,ToPort=$1,IpRanges=[{CidrIp=$MY_CIDR,Description=$2}]" > /dev/null
    echo "Allowed port $1 from $MY_CIDR"
  else
    echo "Port $1 already allowed from $MY_CIDR"
  fi
}

allow_my_ip 8000 "API from my IP"
allow_my_ip 22   "SSH from my IP"

# --- db-sg: only from app-sg ------------------------------------------------
# The source is a security group, not an IP: any interface carrying app-sg is
# allowed, whatever its address. Nothing else, including your laptop, is.
db_rule=$(aws ec2 describe-security-group-rules \
  --filters "Name=group-id,Values=$DB_SG_ID" \
  --query "SecurityGroupRules[?!IsEgress && FromPort==\`5432\` && ReferencedGroupInfo.GroupId=='$APP_SG_ID'].SecurityGroupRuleId | [0]" \
  --output text)
if [[ "$db_rule" == "None" ]]; then
  aws ec2 authorize-security-group-ingress --group-id "$DB_SG_ID" \
    --ip-permissions "IpProtocol=tcp,FromPort=5432,ToPort=5432,UserIdGroupPairs=[{GroupId=$APP_SG_ID,Description=Postgres from app-sg}]" > /dev/null
  echo "Allowed port 5432 on db-sg from $APP_SG_ID"
else
  echo "Port 5432 on db-sg already allowed from $APP_SG_ID"
fi
