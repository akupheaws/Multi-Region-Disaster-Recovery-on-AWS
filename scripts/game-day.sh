#!/usr/bin/env bash
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
scenario=${1:-}
case "$scenario" in
  single-task|regional-checkout|planned-writer|full-region|restore) ;;
  *) echo 'Use single-task, regional-checkout, planned-writer, full-region, or restore.' >&2; exit 2 ;;
esac
source "$root/scripts/lab-env.sh"

public=$(lab '.regions.east.listeners.public')
internal=$(lab '.regions.east.listeners.internal')
public_targets=$(lab '.regions.east.targetGroups.storefront')
internal_targets=$(lab '.regions.east.targetGroups.checkout')
acl=$(lab '.regions.east.dbAcl')
east_db=$(lab '.regions.east.dbArn')
west_db=$(lab '.regions.west.dbArn')
plan=$(lab '.recoveryPlan')
alarm=$(lab '.recoveryAlarm')
marker='{"code":"northline_lab_fault"}'

now() { node -p 'new Date().toISOString()'; }
say() { printf '%s %s\n' "$(now)" "$*"; }

listener() {
  aws_in "$east" elbv2 describe-listeners --listener-arns "$1" --query 'Listeners[0].DefaultActions[0]' --output json
}

set_listener() {
  local arn=$1 action=$2
  aws_in "$east" elbv2 modify-listener --listener-arn "$arn" --default-actions "$action" >/dev/null
}

hold_listener() {
  local arn=$1
  listener "$arn" | jq -e '.Type == "forward"' >/dev/null || return 1
  set_listener "$arn" "$(jq -nc --arg body "$marker" '[{Type:"fixed-response",FixedResponseConfig:{StatusCode:"503",ContentType:"application/json",MessageBody:$body}}]')"
}

restore_listener() {
  local arn=$1 target=$2 current
  current=$(listener "$arn") || return 1
  if jq -e --arg target "$target" '.Type == "forward" and .TargetGroupArn == $target' <<<"$current" >/dev/null; then
    return 0
  fi
  jq -e --arg marker "$marker" '.Type == "fixed-response" and .FixedResponseConfig.MessageBody == $marker' <<<"$current" >/dev/null || {
    echo 'An unexpected listener configuration requires inspection.' >&2; return 1;
  }
  set_listener "$arn" "$(jq -nc --arg target "$target" '[{Type:"forward",TargetGroupArn:$target}]')"
}

db_rule() {
  aws_in "$east" ec2 describe-network-acls --network-acl-ids "$acl" \
    --query 'NetworkAcls[0].Entries[?RuleNumber==`90` && Egress==`false`] | [0]' --output json
}

block_writer_path() {
  [[ "$(db_rule)" == null ]] || { echo 'The lab ACL rule 90 is already in use.' >&2; return 1; }
  aws_in "$east" ec2 create-network-acl-entry --network-acl-id "$acl" --rule-number 90 --no-egress \
    --protocol 6 --rule-action deny --cidr-block 0.0.0.0/0 --port-range From=5432,To=5432
}

restore_writer_path() {
  local entry
  entry=$(db_rule) || return 1
  [[ "$entry" != null ]] || return 0
  jq -e '.RuleAction=="deny" and .Protocol=="6" and .CidrBlock=="0.0.0.0/0" and .PortRange=={From:5432,To:5432}' <<<"$entry" >/dev/null || {
    echo 'ACL rule 90 does not match the lab fault.' >&2; return 1;
  }
  aws_in "$east" ec2 delete-network-acl-entry --network-acl-id "$acl" --rule-number 90 --no-egress
}

global_status() {
  aws_in "$west" rds describe-global-clusters --global-cluster-identifier "$global" \
    --query 'GlobalClusters[0]' --output json
}

writer() {
  global_status | jq -er '.GlobalClusterMembers[] | select(.IsWriter) | .DBClusterArn'
}

wait_writer() {
  local target=$1 deadline=$((SECONDS + 660))
  while (( SECONDS < deadline )); do
    if [[ "$(writer)" == "$target" ]]; then return 0; fi
    sleep 7
  done
  echo "Timed out waiting for writer $target." >&2
  return 1
}

wait_clusters() {
  local deadline=$((SECONDS + 900)) east_state west_state
  while (( SECONDS < deadline )); do
    east_state=$(aws_in "$east" rds describe-db-clusters --db-cluster-identifier "$east_cluster" --query 'DBClusters[0].Status' --output text) || east_state=unknown
    west_state=$(aws_in "$west" rds describe-db-clusters --db-cluster-identifier "$west_cluster" --query 'DBClusters[0].Status' --output text) || west_state=unknown
    if [[ "$east_state" == available && "$west_state" == available ]] &&
      global_status | jq -e '.Status == "available" and (.GlobalClusterMembers | length == 2)' >/dev/null; then
      return 0
    fi
    sleep 10
  done
  echo 'Both Aurora clusters must be available and joined before switchover.' >&2
  return 1
}

planned_switch() {
  local region=$1 target=$2
  wait_clusters || return 1
  aws_in "$region" rds switchover-global-cluster --global-cluster-identifier "$global" \
    --target-db-cluster-identifier "$target" >/dev/null || return 1
  wait_writer "$target"
}

arc_runs() {
  aws_in "$west" arc-region-switch list-plan-executions --plan-arn "$plan" --max-results 25 --no-paginate --output json
}

wait_arc() {
  local region=$1 execution=$2 deadline=$((SECONDS + 660)) phase
  while (( SECONDS < deadline )); do
    phase=$(aws_in "$region" arc-region-switch get-plan-execution --plan-arn "$plan" --execution-id "$execution" \
      --query executionState --output text) || phase=unavailable
    case "$phase" in
      completed) return 0 ;;
      failed|canceled|cancelled|completedWithExceptions|pausedByFailedStep)
        echo "ARC execution $execution is $phase." >&2; return 1 ;;
    esac
    sleep 7
  done
  echo 'Timed out waiting for the ARC execution.' >&2
  return 1
}

return_east() {
  restore_writer_path || return 1
  if [[ "$(writer)" != "$east_db" ]]; then
    wait_clusters || return 1
    local last_activated execution
    last_activated=$(arc_runs | jq -r '
      [.items[]? | select(.executionAction == "activate" and .executionState == "completed")]
      | sort_by(.startTime) | last | .executionRegion // empty
    ') || return 1
    if [[ "$last_activated" == "$west" ]]; then
      execution=$(aws_in "$east" arc-region-switch start-plan-execution --plan-arn "$plan" --action activate \
        --target-region "$east" --mode graceful --comment 'Northline lab planned return' \
        --query executionId --output text) || return 1
      wait_arc "$east" "$execution" || return 1
      wait_writer "$east_db" || return 1
    else
      planned_switch "$east" "$east_db" || return 1
    fi
  fi
  restore_listener "$internal" "$internal_targets" || return 1
  restore_listener "$public" "$public_targets"
}

if [[ "$scenario" == restore ]]; then
  return_east
  node "$root/scripts/smoke.mjs" "$shop" "$east" health 180
  exit
fi
: "${LAB_WRITE_KEY:?Set the lab checkout code for test orders.}"
if [[ "$scenario" == full-region ]]; then
  [[ ${2:-} == --allow-data-loss ]] || { echo 'Use full-region --allow-data-loss for the synthetic lab.' >&2; exit 2; }
  [[ "$(lab '.automaticFailover | tostring')" == true ]] || { echo 'Enable the ARC alarm trigger before this drill.' >&2; exit 1; }
  alarm_state=$(aws_in "$west" cloudwatch describe-alarms --alarm-names "$alarm" --query 'MetricAlarms[0].StateValue' --output text)
  [[ "$alarm_state" == OK ]] || { echo "Start with a healthy baseline. CloudWatch alarm is $alarm_state." >&2; exit 1; }
fi
[[ "$(writer)" == "$east_db" ]] || { echo 'Return the Aurora writer to Virginia first.' >&2; exit 1; }
evidence=${EVIDENCE_DIR:-$root/evidence/$scenario-$(date -u +%Y%m%dT%H%M%SZ)}
mkdir -p "$evidence"
ledger="$evidence/checkout.jsonl"
observer=
dirty=false

stop_observer() {
  if [[ -n "$observer" ]]; then
    kill "$observer" 2>/dev/null || true
    wait "$observer" 2>/dev/null || true
    observer=
  fi
}

cleanup() {
  local status=$1
  trap - EXIT
  stop_observer
  if [[ "$dirty" == true ]]; then
    # Clear network faults. A database move after an interrupted run remains visible to the operator.
    restore_writer_path || status=1
    restore_listener "$internal" "$internal_targets" || status=1
    restore_listener "$public" "$public_targets" || status=1
    if (( status != 0 )); then
      echo 'Inspect the writer and ARC status. Use scripts/game-day.sh restore after ARC is settled.' >&2
    fi
  fi
  printf 'Evidence directory %s\n' "$evidence"
  exit "$status"
}
trap 'cleanup $?' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

node "$root/scripts/smoke.mjs" "$east_url" "$east" order 120 > "$evidence/east-before.json"
node "$root/scripts/smoke.mjs" "$west_url" "$west" order 120 > "$evidence/west-before.json"
node "$root/scripts/smoke.mjs" "$shop" "$east" order 180 > "$evidence/shop-before.json"
LAB_FRESH_CONNECTIONS=1 node "$root/scripts/observe.mjs" "$shop" 1800 > "$ledger" &
observer=$!
baseline_deadline=$((SECONDS + 50))
until jq -e -s 'any(.[]; .checkout.acknowledged and .checkout.acceptedRegion == "us-east-1")' "$ledger" >/dev/null 2>&1; do
  (( SECONDS < baseline_deadline )) || { echo 'The external ledger has no pre-fault receipt.' >&2; exit 1; }
  sleep 2
done

expected=$east
writer_observed=
fault=$(now)
say "Injecting $scenario" | tee "$evidence/timeline.txt"
printf '%s\n' "$fault" > "$evidence/fault-at.txt"
case "$scenario" in
  single-task)
    aws_in "$east" ecs list-tasks --cluster "$east_cluster" --service-name "$east_cluster-checkout" \
      --desired-status RUNNING > "$evidence/tasks-before.json"
    task=$(jq -er '.taskArns | select(length >= 2) | .[0]' "$evidence/tasks-before.json")
    aws_in "$east" ecs stop-task --cluster "$east_cluster" --task "$task" --reason 'Northline lab single task drill' \
      --query 'task.taskArn' --output text > "$evidence/stopped-task.txt"
    replacement_deadline=$((SECONDS + 180))
    while true; do
      aws_in "$east" ecs list-tasks --cluster "$east_cluster" --service-name "$east_cluster-checkout" \
        --desired-status RUNNING > "$evidence/tasks-after.json"
      if jq -e --slurpfile before "$evidence/tasks-before.json" '(.taskArns - $before[0].taskArns) | length > 0' "$evidence/tasks-after.json" >/dev/null; then
        break
      fi
      (( SECONDS < replacement_deadline )) || { echo 'ECS did not launch a replacement task.' >&2; exit 1; }
      sleep 5
    done
    aws_in "$east" ecs wait services-stable --cluster "$east_cluster" --services "$east_cluster-checkout"
    ;;
  regional-checkout)
    dirty=true
    hold_listener "$internal"
    expected=$west
    ;;
  planned-writer)
    planned_switch "$west" "$west_db"
    writer_observed=$(now)
    ;;
  full-region)
    dirty=true
    hold_listener "$public"
    block_writer_path
    expected=$west
    node "$root/scripts/smoke.mjs" "$shop" "$west" browse 240 > "$evidence/west-browse.json"
    wait_writer "$west_db"
    writer_observed=$(now)
    # The same workflow must have activated West after this fault. Capture the AWS execution evidence.
    arc_runs > "$evidence/arc-executions.json"
    execution=$(jq -er --arg prefix "${fault:0:19}" --arg region "$west" '
      [.items[]? | select(.executionAction=="activate" and .executionRegion==$region and (.startTime[0:19] >= $prefix))]
      | sort_by(.startTime) | last | .executionId
    ' "$evidence/arc-executions.json")
    wait_arc "$west" "$execution"
    aws_in "$west" arc-region-switch get-plan-execution --plan-arn "$plan" --execution-id "$execution" > "$evidence/arc-west.json"
    ;;
esac

node "$root/scripts/smoke.mjs" "$shop" "$expected" order 300 > "$evidence/receipt-after.json"
global_status > "$evidence/database-after.json"
if [[ "$scenario" == regional-checkout ]]; then [[ "$(writer)" == "$east_db" ]]; fi
if [[ "$scenario" == full-region || "$scenario" == planned-writer ]]; then [[ "$(writer)" == "$west_db" ]]; fi

# Wait for the external observer to record the checkpoint as well as the interactive smoke check.
report_deadline=$((SECONDS + 35))
until node "$root/scripts/report.mjs" "$ledger" "$scenario" "$fault" "$expected" "$writer_observed" > "$evidence/result.json"; do
  (( SECONDS < report_deadline )) || { echo 'No qualifying receipt in the external ledger.' >&2; exit 1; }
  sleep 2
done
stop_observer
result=0
node "$root/scripts/reconcile.mjs" "$ledger" "$shop" > "$evidence/reconciliation.json" || result=$?
case "$scenario" in
  planned-writer|full-region) return_east ;;
  regional-checkout) restore_listener "$internal" "$internal_targets" ;;
esac
dirty=false
node "$root/scripts/smoke.mjs" "$shop" "$east" health 180 > "$evidence/shop-restored.json"
cat "$evidence/result.json" "$evidence/reconciliation.json"
exit "$result"
