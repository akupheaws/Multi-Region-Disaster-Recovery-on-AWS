#!/usr/bin/env bash
set -euo pipefail
command=${1:?Use aws-infra, aws-deploy, aws-game-day, or runtime.}

fail() { printf '%s\n' "$*" >&2; exit 1; }

if [[ $command == runtime ]]; then
  case ${LAB_SETTINGS_MODE:-} in
    managed)
      config=$(aws --region us-east-1 ssm get-parameter --name "/$LAB_PREFIX/lab-config" \
        --query Parameter.Value --output text) || fail 'Apply the AWS lab infrastructure before using this workflow.'
      key=$(aws --region us-east-1 secretsmanager get-secret-value --secret-id "$LAB_PREFIX/checkout-code" \
        --query SecretString --output text)
      [[ "$key" =~ ^[0-9a-f]{48}$ ]] || fail 'The managed checkout code is invalid.'
      printf '::add-mask::%s\n' "$key"
      ;;
    legacy)
      config=${LEGACY_LAB_CONFIG_JSON:?Set LAB_CONFIG_JSON for the existing lab.}
      key=${LEGACY_LAB_WRITE_KEY:-}
      ;;
    *) fail 'Select the lab identity before loading the runtime settings.' ;;
  esac
  config=$(jq -ce --arg account "$LAB_ACCOUNT_ID" --arg prefix "$LAB_PREFIX" \
    'select(.accountId == $account and .prefix == $prefix)' <<<"$config") ||
    fail 'The lab settings do not match this account and prefix.'
  [[ "$key" != *$'\n'* && "$key" != *$'\r'* ]] || fail 'Use a single-line checkout code.'
  {
    printf 'LAB_CONFIG_JSON=%s\n' "$config"
    printf 'LAB_WRITE_KEY=%s\n' "$key"
  } >> "$GITHUB_ENV"
  exit 0
fi

case $command in
  aws-infra|aws-deploy|aws-game-day) ;;
  *) fail 'Use aws-infra, aws-deploy, aws-game-day, or runtime.' ;;
esac

if [[ -n ${AWS_LAB_SETTINGS:-} ]]; then
  mode=managed
  settings=$(jq -ce 'select(type == "object")' <<<"$AWS_LAB_SETTINGS") ||
    fail 'Copy the GitHubVariableValue output from the CloudFormation stack into AWS_LAB_SETTINGS.'
else
  [[ $command != aws-infra ]] || fail 'Set AWS_LAB_SETTINGS from the CloudFormation stack outputs.'
  mode=legacy
  settings=$(jq -ce 'select(type == "object")' <<<"${LEGACY_LAB_CONFIG_JSON:-null}") ||
    fail 'Set AWS_LAB_SETTINGS and apply the infrastructure, or supply LAB_CONFIG_JSON for an existing lab.'
fi

account=$(jq -er '.accountId | strings' <<<"$settings")
prefix=$(jq -er '.prefix | strings' <<<"$settings")
[[ "$account" =~ ^[0-9]{12}$ && "$prefix" =~ ^[a-z][a-z0-9-]{2,15}[a-z0-9]$ ]] ||
  fail 'The lab account ID or prefix is invalid.'

if [[ $mode == managed ]]; then
  provision_role="arn:aws:iam::$account:role/$prefix-github-infra"
  [[ "$(jq -r .provisionRoleArn <<<"$settings")" == "$provision_role" ]] ||
    fail 'The provisioning role does not match the AWS account and lab prefix.'
  if [[ $command == aws-infra ]]; then
    role=$provision_role
    zone=$(jq -er '.hostedZoneId | strings' <<<"$settings")
    domain=$(jq -er '.shopHostname | strings' <<<"$settings")
    version=$(jq -er '.auroraEngineVersion | strings' <<<"$settings")
    subject=$(jq -er '.githubRepositorySubject | strings' <<<"$settings")
    boundary=$(jq -er '.workloadBoundaryArn | strings' <<<"$settings")
    [[ "$zone" =~ ^Z[A-Z0-9]+$ &&
       "$domain" =~ ^([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z]{2,63}$ &&
       "$version" =~ ^16\.[0-9]+(\.[0-9]+)?$ &&
       "$subject" =~ ^[A-Za-z0-9_.-]+(@[0-9]+)?/[A-Za-z0-9_.-]+(@[0-9]+)?$ &&
       "$boundary" == "arn:aws:iam::$account:policy/$prefix-workload-boundary" ]] ||
      fail 'The CloudFormation lab settings are invalid.'
    {
      printf 'LAB_HOSTED_ZONE_ID=%s\n' "$zone"
      printf 'LAB_SHOP_HOSTNAME=%s\n' "$domain"
      printf 'LAB_ENGINE_VERSION=%s\n' "$version"
      printf 'LAB_GITHUB_SUBJECT=%s\n' "$subject"
      printf 'LAB_WORKLOAD_BOUNDARY=%s\n' "$boundary"
    } >> "$GITHUB_ENV"
  else
    role="arn:aws:iam::$account:role/$prefix-$command"
  fi
else
  if [[ $command == aws-deploy ]]; then
    role=$(jq -er '.deployRoleArn | strings' <<<"$settings")
  else
    role=$(jq -er '.gameDayRoleArn | strings' <<<"$settings")
  fi
  [[ "$role" =~ ^arn:aws:iam::${account}:role/[A-Za-z0-9_+=,.@/-]+$ ]] ||
    fail 'The existing workflow role does not match the AWS account.'
fi

{
  printf 'LAB_SETTINGS_MODE=%s\n' "$mode"
  printf 'LAB_ACCOUNT_ID=%s\n' "$account"
  printf 'LAB_PREFIX=%s\n' "$prefix"
} >> "$GITHUB_ENV"
{
  printf 'role_arn=%s\n' "$role"
  printf 'account_id=%s\n' "$account"
} >> "$GITHUB_OUTPUT"
