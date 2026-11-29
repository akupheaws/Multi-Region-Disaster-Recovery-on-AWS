locals {
  probe_name   = "${var.prefix}-dr-probe"
  plan_name    = "${var.prefix}-dr"
  probe_alarms = "Northline/DisasterRecovery"
  cluster_arns = [aws_rds_cluster.east.arn, aws_rds_cluster.west.arn]
}

resource "aws_cloudwatch_log_group" "probe" {
  provider          = aws.west
  name              = "/aws/lambda/${local.probe_name}"
  retention_in_days = 14
}

resource "aws_iam_role" "probe" {
  name                 = "${var.prefix}-dr-probe"
  permissions_boundary = var.workload_boundary_arn
  assume_role_policy = jsonencode({
    Version   = "2012-10-17"
    Statement = [{ Effect = "Allow", Action = "sts:AssumeRole", Principal = { Service = "lambda.amazonaws.com" } }]
  })
}

resource "aws_iam_role_policy" "probe" {
  role = aws_iam_role.probe.name
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect = "Allow", Resource = "*"
        Action = [
          "ec2:CreateNetworkInterface", "ec2:DescribeNetworkInterfaces", "ec2:DescribeSubnets",
          "ec2:DeleteNetworkInterface", "ec2:AssignPrivateIpAddresses", "ec2:UnassignPrivateIpAddresses",
          "rds:DescribeGlobalClusters", "rds:DescribeDBClusters"
        ]
      },
      {
        Effect    = "Allow", Resource = "*", Action = "cloudwatch:PutMetricData"
        Condition = { StringEquals = { "cloudwatch:namespace" = local.probe_alarms } }
      },
      {
        Effect   = "Allow"
        Action   = ["logs:CreateLogStream", "logs:PutLogEvents"]
        Resource = "${aws_cloudwatch_log_group.probe.arn}:*"
      }
    ]
  })
}

resource "aws_lambda_function" "probe" {
  provider         = aws.west
  function_name    = local.probe_name
  role             = aws_iam_role.probe.arn
  runtime          = "python3.13"
  handler          = "probe.handler"
  filename         = "${path.module}/.probe.zip"
  source_code_hash = filebase64sha256("${path.module}/.probe.zip")
  timeout          = 25
  memory_size      = 192

  vpc_config {
    subnet_ids         = module.west.api_subnet_ids
    security_group_ids = [module.west.api_security_group_id]
  }

  environment {
    variables = {
      LAB_PREFIX      = var.prefix
      EAST_HOST       = local.east_host
      WEST_HOST       = local.west_host
      EAST_DB         = aws_rds_cluster.east.endpoint
      WEST_DB         = aws_rds_cluster.west.reader_endpoint
      EAST_ARN        = aws_rds_cluster.east.arn
      WEST_ARN        = aws_rds_cluster.west.arn
      WEST_CLUSTER_ID = aws_rds_cluster.west.id
      GLOBAL_CLUSTER  = aws_rds_global_cluster.checkout.id
    }
  }

  depends_on = [aws_iam_role_policy.probe, aws_route.west_api_to_east_db, aws_route.east_db_to_west_api]
}

resource "aws_cloudwatch_event_rule" "probe" {
  provider            = aws.west
  name                = local.probe_name
  schedule_expression = "rate(1 minute)"
}

resource "aws_lambda_permission" "eventbridge" {
  provider      = aws.west
  action        = "lambda:InvokeFunction"
  function_name = aws_lambda_function.probe.function_name
  principal     = "events.amazonaws.com"
  source_arn    = aws_cloudwatch_event_rule.probe.arn
}

resource "aws_cloudwatch_event_target" "probe" {
  provider  = aws.west
  rule      = aws_cloudwatch_event_rule.probe.name
  arn       = aws_lambda_function.probe.arn
  target_id = "regional-observer"
  retry_policy {
    maximum_event_age_in_seconds = 60
    maximum_retry_attempts       = 0
  }
  depends_on = [aws_lambda_permission.eventbridge]
}

resource "aws_cloudwatch_metric_alarm" "full_outage" {
  provider            = aws.west
  alarm_name          = "${var.prefix}-east-loss-west-ready"
  alarm_description   = "Two consecutive West samples confirm East app and writer loss with a ready West"
  comparison_operator = "GreaterThanOrEqualToThreshold"
  namespace           = local.probe_alarms
  metric_name         = "EastOutageWithWestReady"
  dimensions          = { Lab = var.prefix }
  statistic           = "Minimum"
  threshold           = 1
  period              = 60
  evaluation_periods  = 2
  datapoints_to_alarm = 2
  treat_missing_data  = "notBreaching"
}

resource "aws_iam_role" "arc" {
  name                 = "${var.prefix}-arc"
  permissions_boundary = var.workload_boundary_arn
  assume_role_policy = jsonencode({
    Version   = "2012-10-17"
    Statement = [{ Effect = "Allow", Action = "sts:AssumeRole", Principal = { Service = "arc-region-switch.amazonaws.com" } }]
  })
}

resource "aws_iam_role_policy" "arc" {
  role = aws_iam_role.arc.name
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect   = "Allow"
        Action   = ["rds:DescribeGlobalClusters", "rds:DescribeDBClusters"]
        Resource = "*"
      },
      {
        Effect   = "Allow"
        Action   = ["cloudwatch:DescribeAlarms", "cloudwatch:DescribeAlarmHistory"]
        Resource = aws_cloudwatch_metric_alarm.full_outage.arn
      },
      {
        Effect   = "Allow"
        Action   = ["rds:FailoverGlobalCluster", "rds:SwitchoverGlobalCluster"]
        Resource = concat(local.cluster_arns, [aws_rds_global_cluster.checkout.arn])
      },
      {
        Effect = "Allow"
        Action = "arc-region-switch:StartPlanExecution"
        Resource = [
          "arn:aws:arc-region-switch::${var.account_id}:plan/${local.plan_name}",
          "arn:aws:arc-region-switch::${var.account_id}:plan/${local.plan_name}/*"
        ]
      }
    ]
  })
}

resource "aws_arcregionswitch_plan" "checkout" {
  name                            = local.plan_name
  description                     = "Promote the West writer during a confirmed East outage and switch back after recovery"
  execution_role                  = aws_iam_role.arc.arn
  recovery_approach               = "activePassive"
  regions                         = [local.east_region, local.west_region]
  primary_region                  = local.east_region
  recovery_time_objective_minutes = 5

  associated_alarms {
    map_block_key       = "east-outage"
    alarm_type          = "trigger"
    resource_identifier = aws_cloudwatch_metric_alarm.full_outage.arn
  }

  workflow {
    workflow_target_action = "activate"
    workflow_target_region = local.west_region
    step {
      name                 = "PromoteWestWriter"
      execution_block_type = "AuroraGlobalDatabase"
      global_aurora_config {
        behavior                  = "failover"
        database_cluster_arns     = local.cluster_arns
        global_cluster_identifier = aws_rds_global_cluster.checkout.id
        timeout_minutes           = 10
      }
    }
  }

  workflow {
    workflow_target_action = "activate"
    workflow_target_region = local.east_region
    step {
      name                 = "ReturnWriterEast"
      execution_block_type = "AuroraGlobalDatabase"
      global_aurora_config {
        behavior                  = "switchoverOnly"
        database_cluster_arns     = local.cluster_arns
        global_cluster_identifier = aws_rds_global_cluster.checkout.id
        timeout_minutes           = 10
      }
    }
  }

  dynamic "triggers" {
    for_each = var.automatic_writer_failover ? [1] : []
    content {
      description                          = "Trigger after the independent West probe confirms the full East outage"
      min_delay_minutes_between_executions = 5
      action                               = "activate"
      target_region                        = local.west_region
      conditions {
        associated_alarm_name = "east-outage"
        condition             = "red"
      }
    }
  }

  depends_on = [aws_iam_role_policy.arc, aws_rds_cluster_instance.east, aws_rds_cluster_instance.west]
}

resource "aws_cloudwatch_dashboard" "drill" {
  dashboard_name = "${var.prefix}-drill"
  dashboard_body = jsonencode({
    widgets = [
      {
        type = "metric", width = 12, height = 6
        properties = {
          title = "Observed by Oregon", view = "timeSeries", region = local.west_region, stat = "Minimum", period = 60
          metrics = [for name in [
            "EastTrafficReady", "EastDatabaseReachable", "WestTrafficReady", "WestDatabaseReachable",
            "WestEligibleForPromotion", "EastOutageWithWestReady"
          ] : [local.probe_alarms, name, "Lab", var.prefix]]
        }
      },
      {
        type = "metric", width = 12, height = 6
        properties = {
          title = "Route 53 endpoint health", view = "timeSeries", region = local.east_region, stat = "Minimum", period = 60
          metrics = [for key, probe in aws_route53_health_check.storefront :
            ["AWS/Route53", "HealthCheckStatus", "HealthCheckId", probe.id, { label = key }]
          ]
        }
      },
      {
        type = "metric", width = 12, height = 6
        properties = {
          title   = "Order-data lag while Oregon is the replica", view = "timeSeries", region = local.west_region, stat = "Maximum", period = 60
          metrics = [["AWS/RDS", "AuroraGlobalDBRPOLag", "DBClusterIdentifier", aws_rds_cluster.west.id]]
        }
      },
      {
        type = "metric", width = 12, height = 6
        properties = {
          title = "ECS CPU utilization", view = "timeSeries", region = local.east_region, stat = "Average", period = 60
          metrics = concat([for reg, name in { (local.east_region) = module.east.cluster.name, (local.west_region) = module.west.cluster.name } : [
            for service in ["storefront", "checkout"] :
            ["AWS/ECS", "CPUUtilization", "ClusterName", name, "ServiceName", "${name}-${service}", { region = reg, label = "${reg} ${service}" }]
          ]]...)
        }
      }
    ]
  })
}
