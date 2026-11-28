output "lab" {
  description = "Non-secret deployment and drill settings. Use as the GitHub LAB_CONFIG_JSON variable."
  value = {
    accountId = var.account_id
    prefix    = var.prefix
    url       = "https://${var.shop_hostname}"
    regions = {
      east = {
        region       = local.east_region
        url          = "https://${local.east_host}"
        cluster      = module.east.cluster.name
        listeners    = module.east.listeners
        targetGroups = module.east.target_groups
        dbAcl        = module.east.db_acl.id
        dbArn        = aws_rds_cluster.east.arn
      }
      west = {
        region       = local.west_region
        url          = "https://${local.west_host}"
        cluster      = module.west.cluster.name
        listeners    = module.west.listeners
        targetGroups = module.west.target_groups
        dbAcl        = module.west.db_acl.id
        dbArn        = aws_rds_cluster.west.arn
      }
    }
    globalDatabase    = aws_rds_global_cluster.checkout.id
    globalWriter      = data.aws_rds_global_cluster.writer.endpoint
    recoveryPlan      = aws_arcregionswitch_plan.checkout.arn
    recoveryAlarm     = aws_cloudwatch_metric_alarm.full_outage.alarm_name
    dashboard         = aws_cloudwatch_dashboard.drill.dashboard_name
    automaticFailover = var.automatic_writer_failover
    deployRoleArn     = aws_iam_role.github["aws-deploy"].arn
    gameDayRoleArn    = aws_iam_role.github["aws-game-day"].arn
  }
}
