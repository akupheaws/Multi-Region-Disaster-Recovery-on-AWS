#!/usr/bin/env bash
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
operation=${1:?Use plan, apply, or destroy.}
case $operation in
  plan|apply) ;;
  destroy)
    [[ ${CONFIRM_DESTROY:-false} == true ]] || {
      echo 'Select the destroy confirmation in the workflow to remove the lab.' >&2
      exit 2
    }
    ;;
  *) echo 'Use plan, apply, or destroy.' >&2; exit 2 ;;
esac

export AWS_PAGER="" TF_IN_AUTOMATION=1
bucket="$LAB_PREFIX-$LAB_ACCOUNT_ID-tfstate"
if [[ $operation == destroy ]]; then
  aws --region us-east-1 s3api head-bucket --bucket "$bucket" --expected-bucket-owner "$LAB_ACCOUNT_ID"
else
  aws --region us-east-1 route53 get-hosted-zone --id "$LAB_HOSTED_ZONE_ID" --output json |
    node "$root/scripts/check-dns-delegation.mjs" "$LAB_SHOP_HOSTNAME"
  "$root/scripts/preflight.sh" "$LAB_ACCOUNT_ID" "$LAB_ENGINE_VERSION"
  "$root/scripts/bootstrap-aws.sh" "$LAB_ACCOUNT_ID" "$LAB_PREFIX" --checkout-code
fi

key=$(aws --region us-east-1 secretsmanager get-secret-value --secret-id "$LAB_PREFIX/checkout-code" \
  --query SecretString --output text)
[[ "$key" =~ ^[0-9a-f]{48}$ ]] || { echo 'The managed checkout code is invalid.' >&2; exit 1; }
printf '::add-mask::%s\n' "$key"
write_digest=$(printf '%s' "$key" | openssl dgst -sha256 -r)
export TF_VAR_write_access_sha256=${write_digest%% *}
unset key

export TF_VAR_account_id="$LAB_ACCOUNT_ID"
export TF_VAR_prefix="$LAB_PREFIX"
export TF_VAR_hosted_zone_id="$LAB_HOSTED_ZONE_ID"
export TF_VAR_shop_hostname="$LAB_SHOP_HOSTNAME"
export TF_VAR_aurora_engine_version="$LAB_ENGINE_VERSION"
export TF_VAR_github_repository_subject="$LAB_GITHUB_SUBJECT"
export TF_VAR_workload_boundary_arn="$LAB_WORKLOAD_BOUNDARY"
export TF_VAR_create_github_oidc_provider=false TF_VAR_publish_lab_config=true

scratch=$(mktemp -d)
trap 'rm -rf -- "$scratch"' EXIT
"$root/scripts/package-probe.sh"
terraform -chdir="$root/infra" init -input=false -lockfile=readonly \
  -backend-config=backend.hcl.example "-backend-config=bucket=$bucket"

provider_address='aws_iam_openid_connect_provider.github[0]'
if ! addresses=$(terraform -chdir="$root/infra" state list 2>"$scratch/state-error"); then
  if ! grep -Fq 'No state file was found' "$scratch/state-error"; then
    cat "$scratch/state-error" >&2
    exit 1
  fi
fi
if grep -Fxq "$provider_address" <<<"$addresses"; then
  if [[ $operation == plan ]]; then
    # Keep the old provider visible in a preview without transferring state ownership.
    export TF_VAR_create_github_oidc_provider=true
  else
    echo 'Preserving the existing account OIDC provider and removing it from workload state.'
    terraform -chdir="$root/infra" state rm -lock-timeout=5m "$provider_address"
  fi
fi

plan_args=(plan -input=false -no-color -lock-timeout=5m -out="$scratch/lab.tfplan")
if [[ $operation == destroy ]]; then plan_args+=(-destroy); fi
"$root/scripts/tf.sh" "${plan_args[@]}"

if [[ $operation != plan ]]; then
  "$root/scripts/tf.sh" apply -input=false -no-color -lock-timeout=5m "$scratch/lab.tfplan"
fi

if [[ -n ${GITHUB_STEP_SUMMARY:-} ]]; then
  {
    printf '### AWS infrastructure · %s\n\n' "$operation"
    case $operation in
      plan) printf 'Review the Terraform changes in the job log. Run **apply** when you are ready to provision.\n' ;;
      apply) printf 'The lab is provisioned. Run **Deploy AWS storefront and checkout** to release the application to both Regions.\n' ;;
      destroy) printf 'Terraform removed the workload. The identity stack, state bucket, and bootstrap secrets are available for reuse.\n' ;;
    esac
  } >> "$GITHUB_STEP_SUMMARY"
fi
