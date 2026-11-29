#!/usr/bin/env bash
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
if (( $# > 1 )); then
  echo 'Usage: deploy.sh [SCANNED_IMAGES_MANIFEST]' >&2
  exit 2
fi
: "${LAB_WRITE_KEY:?Set the lab checkout code for verification.}"
manifest=${1:-}
if [[ -z $manifest ]]; then
  tag=${IMAGE_TAG:-release-$(date -u +%Y%m%d%H%M%S)}
  reports=${SCAN_REPORT_DIR:-"$root/evidence/container-scans/$tag"}
  "$root/scripts/build-and-scan-images.sh" "$tag" "$reports"
  manifest="$reports/images.json"
fi
tag=$(jq -er '.tag | select(type == "string" and test("^[a-zA-Z0-9_][a-zA-Z0-9_.-]{0,127}$"))' "$manifest")
[[ -z ${IMAGE_TAG:-} || $tag == "$IMAGE_TAG" ]]

scanned_image() {
  jq -er --arg service "$1" --arg field "$2" \
    '.images[$service][$field] | select(type == "string" and test("^sha256:[0-9a-f]{64}$"))' "$manifest"
}

# Resolve the scanned IDs before accessing AWS. The build tags can be changed independently.
reports=$(dirname "$manifest")
for service in storefront checkout; do
  image_id=$(scanned_image "$service" imageId)
  config_digest=$(scanned_image "$service" configDigest)
  findings=$(jq -ce --arg digest "$config_digest" -f "$root/scripts/image-release-policy.jq" "$reports/$service.json")
  if [[ $(jq -r length <<< "$findings") != 0 ]]; then
    printf '%s image failed the release policy.\n' "$service" >&2
    exit 1
  fi
  [[ "$(docker image inspect --format '{{.Id}}' "$image_id")" == "$image_id" ]]
done

source "$root/scripts/lab-env.sh"
tmp=$(mktemp -d)
trap 'rm -rf -- "$tmp"' EXIT

registry() { printf '%s.dkr.ecr.%s.amazonaws.com' "$account" "$1"; }

for region in "$east" "$west"; do
  aws_in "$region" ecr get-login-password | docker login --username AWS --password-stdin "$(registry "$region")"
done

for service in storefront checkout; do
  image_id=$(scanned_image "$service" imageId)
  for region in "$east" "$west"; do
    image="$(registry "$region")/$prefix/$service:$tag"
    docker tag "$image_id" "$image"
    docker push "$image"
    digest=$(aws_in "$region" ecr describe-images --repository-name "$prefix/$service" \
      --image-ids "imageTag=$tag" --query 'imageDetails[0].imageDigest' --output text)
    [[ "$digest" =~ ^sha256:[0-9a-f]{64}$ ]]
    printf '%s\n' "$digest" > "$tmp/$region-$service"
    printf 'Published %s to %s at %s\n' "$service" "$region" "$digest"
  done
done

release() {
  local region=$1 cluster=$2 task=$3 service=$4 uri
  uri="$(registry "$region")/$prefix/$service@$(cat "$tmp/$region-$service")"
  aws_in "$region" ecs describe-task-definition --task-definition "$cluster-$task-base" |
    jq --arg family "$cluster-$task" --arg uri "$uri" '
      .taskDefinition | {
        family: $family, taskRoleArn, executionRoleArn, networkMode, containerDefinitions,
        volumes, placementConstraints, requiresCompatibilities, cpu, memory, runtimePlatform
      } | with_entries(select(.value != null)) | .containerDefinitions[0].image = $uri
    ' > "$tmp/register.json"
  aws_in "$region" ecs register-task-definition --cli-input-json "file://$tmp/register.json" \
    --query 'taskDefinition.taskDefinitionArn' --output text
}

if [[ ${BOOTSTRAP_SCHEMA:-true} == true ]]; then
  revision=$(release "$east" "$east_cluster" bootstrap checkout)
  network=$(aws_in "$east" ecs describe-services --cluster "$east_cluster" --services "$east_cluster-checkout" \
    --query 'services[0].networkConfiguration' --output json)
  task=$(aws_in "$east" ecs run-task --cluster "$east_cluster" --launch-type FARGATE \
    --task-definition "$revision" --network-configuration "$network" |
    jq -er 'if (.failures | length) > 0 then error(.failures | tostring) else .tasks[0].taskArn end')
  aws_in "$east" ecs wait tasks-stopped --cluster "$east_cluster" --tasks "$task"
  aws_in "$east" ecs describe-tasks --cluster "$east_cluster" --tasks "$task" |
    jq -e '.tasks[0] | {taskArn, stoppedReason, exit: .containers[0].exitCode} | if .exit == 0 then . else error(tostring) end'
fi

roll_region() {
  local region=$1 cluster=$2 url=$3 service revision current count
  for service in checkout storefront; do
    revision=$(release "$region" "$cluster" "$service" "$service")
    current=$(aws_in "$region" ecs describe-services --cluster "$cluster" --services "$cluster-$service" \
      --query 'services[0].desiredCount' --output text)
    [[ "$current" =~ ^[0-9]+$ ]]
    count=$(( current < 2 ? 2 : current ))
    aws_in "$region" ecs update-service --cluster "$cluster" --service "$cluster-$service" \
      --task-definition "$revision" --desired-count "$count" >/dev/null
    aws_in "$region" ecs wait services-stable --cluster "$cluster" --services "$cluster-$service"
    aws_in "$region" ecs describe-services --cluster "$cluster" --services "$cluster-$service" |
      jq -e --arg wanted "$revision" '.services[0] | .taskDefinition == $wanted and .deployments[0].rolloutState == "COMPLETED"' >/dev/null
    aws_in "$region" application-autoscaling register-scalable-target --service-namespace ecs \
      --resource-id "service/$cluster/$cluster-$service" --scalable-dimension ecs:service:DesiredCount \
      --min-capacity 2 --max-capacity 6 >/dev/null
  done
  node "$root/scripts/smoke.mjs" "$url" "$region" order 120
}

roll_region "$west" "$west_cluster" "$west_url"
roll_region "$east" "$east_cluster" "$east_url"
node "$root/scripts/smoke.mjs" "$shop" "$east" order 180
