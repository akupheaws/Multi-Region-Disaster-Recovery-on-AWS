#!/usr/bin/env bash
set -euo pipefail
account=${1:?Usage: scripts/preflight.sh ACCOUNT_ID AURORA_ENGINE_VERSION}
version=${2:?Specify the exact Aurora PostgreSQL 16 version.}
actual=$(aws --region us-east-1 sts get-caller-identity --query Account --output text)
[[ "$actual" == "$account" ]] || { echo 'AWS identity is in a different account.' >&2; exit 1; }
for region in us-east-1 us-west-2; do
  supported=$(aws --region "$region" rds describe-db-engine-versions --engine aurora-postgresql \
    --engine-version "$version" --query 'DBEngineVersions[0].SupportsGlobalDatabases' --output text)
  [[ "$supported" == True ]] || { echo "$version lacks Aurora Global Database support in $region." >&2; exit 1; }
  sizes=$(aws --region "$region" rds describe-orderable-db-instance-options --engine aurora-postgresql \
    --engine-version "$version" --db-instance-class db.serverless --query 'length(OrderableDBInstanceOptions)' --output json)
  (( sizes > 0 )) || { echo "Serverless v2 $version is unavailable in $region." >&2; exit 1; }
  printf '%s supports Aurora PostgreSQL %s and db.serverless.\n' "$region" "$version"
  aws --region "$region" service-quotas list-service-quotas --service-code fargate \
    --query "Quotas[?contains(QuotaName,'On-Demand')].[QuotaName,Value]" --output table
done
