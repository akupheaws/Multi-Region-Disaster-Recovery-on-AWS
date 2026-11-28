# Source from a lab script after setting root to the repository directory.
export AWS_PAGER=""
lab_config=${LAB_CONFIG_JSON:-}
if [[ -z $lab_config ]]; then
  lab_config=$(terraform -chdir="$root/infra" output -json lab)
fi
lab() { jq -er "$1" <<<"$lab_config"; }
aws_in() {
  local region=$1
  shift
  aws --region "$region" "$@"
}
account=$(lab '.accountId | select(test("^[0-9]{12}$"))')
prefix=$(lab '.prefix | select(test("^[a-z][a-z0-9-]{2,15}[a-z0-9]$"))')
east=$(lab '.regions.east.region | select(. == "us-east-1")')
west=$(lab '.regions.west.region | select(. == "us-west-2")')
shop=$(lab '.url | select(startswith("https://"))')
east_url=$(lab '.regions.east.url')
west_url=$(lab '.regions.west.url')
east_cluster=$(lab '.regions.east.cluster')
west_cluster=$(lab '.regions.west.cluster')
global=$(lab '.globalDatabase')
identified=$(aws_in "$west" sts get-caller-identity --query Account --output text)
[[ "$identified" == "$account" ]] || { echo 'AWS identity does not match the lab account.' >&2; exit 1; }
