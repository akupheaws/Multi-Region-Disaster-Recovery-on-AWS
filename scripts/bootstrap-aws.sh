#!/usr/bin/env bash
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
account=${1:?Usage: scripts/bootstrap-aws.sh ACCOUNT_ID [PREFIX] [--checkout-code]}
prefix=${2:-northline-aws}
secrets=(db-admin db-runtime)
case ${3:-} in
  --checkout-code) secrets+=(checkout-code) ;;
  '') ;;
  *) echo 'Use --checkout-code to add the managed lab checkout secret.' >&2; exit 2 ;;
esac
[[ $account =~ ^[0-9]{12}$ && $prefix =~ ^[a-z][a-z0-9-]{2,15}[a-z0-9]$ ]]
actual=$(aws --region us-east-1 sts get-caller-identity --query Account --output text)
[[ "$actual" == "$account" ]] || { echo 'AWS identity is in a different account.' >&2; exit 1; }

bucket="$prefix-$account-tfstate"
if [[ -f "$root/infra/backend.hcl" ]]; then
  existing_bucket=$(awk -F '"' '/^[[:space:]]*bucket[[:space:]]*=/ { print $2; exit }' "$root/infra/backend.hcl")
  [[ "$existing_bucket" == "$bucket" ]] || { echo 'The backend file points to a different state bucket.' >&2; exit 1; }
fi
if ! aws --region us-east-1 s3api head-bucket --bucket "$bucket" --expected-bucket-owner "$account" 2>/dev/null; then
  # Keep the default-region bucket creation safe on retry. Recreating one you own can reset its ACL.
  owned=$(aws --region us-east-1 s3api list-buckets --query "Buckets[?Name=='$bucket'].Name | [0]" --output text)
  [[ "$owned" != "$bucket" ]] || { echo 'An owned state bucket could not be opened. Check its region and permissions.' >&2; exit 1; }
  aws --region us-east-1 s3api create-bucket --bucket "$bucket" >/dev/null
fi
aws --region us-east-1 s3api put-public-access-block --bucket "$bucket" --expected-bucket-owner "$account" \
  --public-access-block-configuration 'BlockPublicAcls=true,IgnorePublicAcls=true,BlockPublicPolicy=true,RestrictPublicBuckets=true'
aws --region us-east-1 s3api put-bucket-versioning --bucket "$bucket" --expected-bucket-owner "$account" \
  --versioning-configuration Status=Enabled
aws --region us-east-1 s3api put-bucket-encryption --bucket "$bucket" --expected-bucket-owner "$account" \
  --server-side-encryption-configuration '{"Rules":[{"ApplyServerSideEncryptionByDefault":{"SSEAlgorithm":"AES256"}}]}'

umask 077
scratch=$(mktemp -d)
trap 'rm -rf -- "$scratch"' EXIT
for name in "${secrets[@]}"; do
  secret="$prefix/$name"
  if aws --region us-east-1 secretsmanager describe-secret --secret-id "$secret" >"$scratch/metadata" 2>"$scratch/error"; then
    jq -e --arg prefix "$prefix" '(.DeletedDate | not) and any(.Tags[]?; .Key == "Project" and .Value == $prefix)' "$scratch/metadata" >/dev/null || {
      echo "Secret $secret is pending deletion or belongs to another project." >&2
      exit 1
    }
  else
    if ! grep -Fq 'ResourceNotFoundException' "$scratch/error"; then
      cat "$scratch/error" >&2
      exit 1
    fi
    printf '%s' "$(openssl rand -hex 24)" > "$scratch/value"
    aws --region us-east-1 secretsmanager create-secret --name "$secret" \
      --secret-string "file://$scratch/value" --tags "Key=Project,Value=$prefix" >/dev/null
    rm -f "$scratch/value"
  fi
done

status=$(aws --region us-east-1 secretsmanager describe-secret --secret-id "$prefix/db-runtime" \
  --query 'ReplicationStatus[?Region==`us-west-2`].Status | [0]' --output text)
if [[ $status == None ]]; then
  aws --region us-east-1 secretsmanager replicate-secret-to-regions --secret-id "$prefix/db-runtime" \
    --add-replica-regions Region=us-west-2 >/dev/null
fi
for attempt in $(seq 1 40); do
  status=$(aws --region us-east-1 secretsmanager describe-secret --secret-id "$prefix/db-runtime" \
    --query 'ReplicationStatus[?Region==`us-west-2`].Status | [0]' --output text)
  [[ $status != Failed ]] || { echo 'Secret replication failed. Inspect the East secret replication status.' >&2; exit 1; }
  if [[ $status == InSync ]]; then
    if [[ ! -e $root/infra/backend.hcl ]]; then
      sed "s/northline-aws-123456789012-tfstate/$bucket/" "$root/infra/backend.hcl.example" > "$root/infra/backend.hcl"
    fi
    echo "State bucket $bucket and lab secrets are ready."
    exit 0
  fi
  sleep 3
done
echo 'Timed out waiting for the Oregon runtime secret.' >&2
exit 1
