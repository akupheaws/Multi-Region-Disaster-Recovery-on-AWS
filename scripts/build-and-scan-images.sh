#!/usr/bin/env bash
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
tag=${1:?Usage: build-and-scan-images.sh IMAGE_TAG [REPORT_DIRECTORY]}
reports=${2:-"${root}/evidence/container-scans/${tag}"}
[[ "$tag" =~ ^[a-zA-Z0-9_][a-zA-Z0-9_.-]{0,127}$ ]] || { echo 'Invalid Docker image tag.' >&2; exit 2; }
mkdir -p "$reports"
rm -f -- "$reports/images.json" "$reports/storefront.json" "$reports/checkout.json"

tmp=$(mktemp -d)
trap 'rm -rf -- "$tmp"' EXIT
mkdir "$tmp/images" "$tmp/cache"
# Official Trivy v0.76.2 OCI index for amd64 and arm64 hosts.
scanner='ghcr.io/aquasecurity/trivy:0.76.2@sha256:8f6bb947dbc528902e11f2f5be52f7b519f6a39d5d148f41166f2040499768fb'
blocked=0

for service in storefront checkout; do
  context=$service
  [[ "$service" != checkout ]] || context=checkout-api
  candidate="northline-build/$service:$tag"
  docker buildx build --load --pull --platform linux/amd64 --tag "$candidate" "$root/app/$context"
  image_id=$(docker image inspect --format '{{.Id}}' "$candidate")
  [[ "$image_id" =~ ^sha256:[0-9a-f]{64}$ ]]
  docker image save --output "$tmp/images/$service.tar" "$image_id"

  docker run --rm --user "$(id -u):$(id -g)" --cap-drop ALL --security-opt no-new-privileges \
    --mount "type=bind,src=$tmp/images,dst=/images,readonly" \
    --mount "type=bind,src=$tmp/cache,dst=/cache" \
    "$scanner" --cache-dir /cache image --input "/images/$service.tar" \
    --scanners vuln --format json --no-progress --timeout 5m > "$tmp/$service.json"

  findings=$(jq -ce --arg id "$image_id" -f "$root/scripts/image-release-policy.jq" "$tmp/$service.json")
  mv "$tmp/$service.json" "$reports/$service.json"
  printf '%s\n' "$image_id" > "$tmp/$service.id"
  count=$(jq -r length <<< "$findings")
  printf '%s %s · %s high or critical findings with a published fix\n' "$service" "$image_id" "$count"
  if (( count > 0 )); then
    jq . <<< "$findings" >&2
    blocked=1
  fi
done

if (( blocked )); then
  printf 'Image release stopped. Review the reports in %s.\n' "$reports" >&2
  exit 1
fi

# Publish the release manifest only after both images pass.
jq -n --arg tag "$tag" --arg storefront "$(cat "$tmp/storefront.id")" \
  --arg checkout "$(cat "$tmp/checkout.id")" \
  '{tag: $tag, images: {storefront: $storefront, checkout: $checkout}}' > "$reports/images.json"
printf 'Both images passed. Reports and image IDs are in %s.\n' "$reports"
