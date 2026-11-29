resource "aws_iam_openid_connect_provider" "github" {
  count          = var.create_github_oidc_provider ? 1 : 0
  url            = "https://token.actions.githubusercontent.com"
  client_id_list = ["sts.amazonaws.com"]
}

data "aws_iam_openid_connect_provider" "github" {
  count = var.create_github_oidc_provider ? 0 : 1
  arn   = "arn:aws:iam::${var.account_id}:oidc-provider/token.actions.githubusercontent.com"
}

locals {
  github_identity_arn = var.create_github_oidc_provider ? aws_iam_openid_connect_provider.github[0].arn : data.aws_iam_openid_connect_provider.github[0].arn
  github_environments = toset(["aws-deploy", "aws-game-day"])
  service_arns        = concat(values(module.east.services), values(module.west.services))
  all_ecs_tasks = [for region, label in { (local.east_region) = "east", (local.west_region) = "west" } :
    "arn:aws:ecs:${region}:${var.account_id}:task/${var.prefix}-${label}/*"
  ]
}

resource "aws_iam_role" "github" {
  for_each             = local.github_environments
  name                 = "${var.prefix}-${each.key}"
  max_session_duration = 3600
  permissions_boundary = var.workload_boundary_arn

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Federated = local.github_identity_arn }
      Action    = "sts:AssumeRoleWithWebIdentity"
      Condition = {
        StringEquals = {
          "token.actions.githubusercontent.com:aud" = "sts.amazonaws.com"
          "token.actions.githubusercontent.com:sub" = "repo:${var.github_repository_subject}:environment:${each.key}"
        }
      }
    }]
  })
}

data "aws_secretsmanager_secret" "checkout_code" {
  count = var.publish_lab_config ? 1 : 0
  name  = "${var.prefix}/checkout-code"
}

resource "aws_iam_role_policy" "workflow_settings" {
  for_each = var.publish_lab_config ? local.github_environments : toset([])
  name     = "read-lab-settings"
  role     = aws_iam_role.github[each.key].name
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect   = "Allow"
        Action   = "ssm:GetParameter"
        Resource = aws_ssm_parameter.lab_config[0].arn
      },
      {
        Effect   = "Allow"
        Action   = "secretsmanager:GetSecretValue"
        Resource = data.aws_secretsmanager_secret.checkout_code[0].arn
      }
    ]
  })
}

resource "aws_iam_role_policy" "deploy" {
  role = aws_iam_role.github["aws-deploy"].name
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect = "Allow", Resource = "*"
        Action = [
          "ecr:GetAuthorizationToken", "ecs:DescribeTaskDefinition", "ecs:RegisterTaskDefinition"
        ]
      },
      {
        Effect   = "Allow"
        Action   = ["ecr:BatchCheckLayerAvailability", "ecr:BatchGetImage", "ecr:CompleteLayerUpload", "ecr:DescribeImages", "ecr:GetDownloadUrlForLayer", "ecr:InitiateLayerUpload", "ecr:PutImage", "ecr:UploadLayerPart"]
        Resource = concat(module.east.repo_arns, module.west.repo_arns)
      },
      {
        Effect    = "Allow"
        Action    = ["iam:PassRole"]
        Resource  = concat(module.east.execution_role_arns, module.west.execution_role_arns)
        Condition = { StringEquals = { "iam:PassedToService" = "ecs-tasks.amazonaws.com" } }
      },
      {
        Effect   = "Allow"
        Action   = ["ecs:DescribeServices", "ecs:UpdateService"]
        Resource = local.service_arns
      },
      {
        Effect    = "Allow"
        Action    = "ecs:RunTask"
        Resource  = "arn:aws:ecs:${local.east_region}:${var.account_id}:task-definition/${var.prefix}-east-bootstrap:*"
        Condition = { ArnEquals = { "ecs:cluster" = module.east.cluster.arn } }
      },
      {
        Effect = "Allow", Action = "ecs:DescribeTasks", Resource = local.all_ecs_tasks
      },
      {
        Effect   = "Allow"
        Action   = "application-autoscaling:RegisterScalableTarget"
        Resource = concat(module.east.autoscaling_arns, module.west.autoscaling_arns)
      }
    ]
  })
}

resource "aws_iam_role_policy" "game_day" {
  role = aws_iam_role.github["aws-game-day"].name
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect = "Allow", Resource = "*"
        Action = [
          "ec2:DescribeNetworkAcls", "ecs:ListTasks", "rds:DescribeGlobalClusters",
          "rds:DescribeDBClusters", "elasticloadbalancing:DescribeListeners"
        ]
      },
      {
        Effect   = "Allow"
        Action   = ["ecs:DescribeServices"]
        Resource = local.service_arns
      },
      {
        Effect   = "Allow"
        Action   = ["ecs:DescribeTasks", "ecs:StopTask"]
        Resource = "arn:aws:ecs:${local.east_region}:${var.account_id}:task/${var.prefix}-east/*"
      },
      {
        Effect   = "Allow"
        Action   = "elasticloadbalancing:ModifyListener"
        Resource = values(module.east.listeners)
      },
      {
        Effect   = "Allow"
        Action   = ["ec2:CreateNetworkAclEntry", "ec2:DeleteNetworkAclEntry"]
        Resource = module.east.db_acl.arn
      },
      {
        Effect   = "Allow"
        Action   = ["rds:SwitchoverGlobalCluster"]
        Resource = concat(local.cluster_arns, [aws_rds_global_cluster.checkout.arn])
      },
      {
        Effect   = "Allow"
        Action   = ["arc-region-switch:GetPlan", "arc-region-switch:ListPlanExecutions", "arc-region-switch:GetPlanExecution", "arc-region-switch:StartPlanExecution"]
        Resource = aws_arcregionswitch_plan.checkout.arn
      },
      {
        Effect   = "Allow"
        Action   = ["cloudwatch:DescribeAlarms"]
        Resource = aws_cloudwatch_metric_alarm.full_outage.arn
      }
    ]
  })
}
