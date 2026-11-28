#!/usr/bin/env bash
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
: "${LAB_ACCOUNT_ID:?Set LAB_ACCOUNT_ID before running Terraform.}"
: "${LAB_PREFIX:?Set LAB_PREFIX before running Terraform.}"
[[ "$LAB_ACCOUNT_ID" =~ ^[0-9]{12}$ && "$LAB_PREFIX" =~ ^[a-z][a-z0-9-]{2,15}[a-z0-9]$ ]]
actual=$(aws --region us-east-1 sts get-caller-identity --query Account --output text)
[[ "$actual" == "$LAB_ACCOUNT_ID" ]] || { echo 'AWS identity is in a different account.' >&2; exit 1; }
TF_VAR_db_admin_password=$(aws --region us-east-1 secretsmanager get-secret-value --secret-id "$LAB_PREFIX/db-admin" \
  --query SecretString --output text)
[[ "$TF_VAR_db_admin_password" =~ ^[0-9a-f]{48}$ ]] || { echo 'Expected a generated database password.' >&2; exit 1; }
export TF_VAR_db_admin_password
exec terraform -chdir="$root/infra" "$@"
