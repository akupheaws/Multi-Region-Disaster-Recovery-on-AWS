mock_provider "aws" {
  mock_data "aws_availability_zones" {
    defaults = { names = ["us-east-1a", "us-east-1b"] }
  }
  mock_data "aws_route53_zone" {
    defaults = { name = "example.com", private_zone = false }
  }
}

mock_provider "aws" {
  alias = "west"
  mock_data "aws_availability_zones" {
    defaults = { names = ["us-west-2a", "us-west-2b"] }
  }
}

variables {
  db_admin_password         = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
  account_id                = "123456789012"
  prefix                    = "northline-test"
  shop_hostname             = "shop.example.com"
  hosted_zone_id            = "Z0123456789EXAMPLE"
  aurora_engine_version     = "16.12"
  write_access_sha256       = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
  github_repository_subject = "owner@1234/repo@5678"
}

run "active_passive" {
  command = plan

  assert {
    condition = (
      aws_route53_record.shop["east"].failover_routing_policy[0].type == "PRIMARY" &&
      aws_route53_record.shop["west"].failover_routing_policy[0].type == "SECONDARY" &&
      aws_route53_record.shop["east"].type == "CNAME" &&
      aws_route53_record.shop["east"].ttl == 30 &&
      aws_route53_health_check.storefront["east"].resource_path == "/traffic-ready" &&
      aws_route53_health_check.storefront["west"].resource_path == "/traffic-ready"
    )
    error_message = "The HTTPS hostname must prefer Virginia and monitor both regional traffic paths."
  }

  assert {
    condition = (
      length(module.east.api_subnet_ids) == 2 &&
      length(module.west.api_subnet_ids) == 2 &&
      length(aws_route.east_api_to_west_db) == 4 &&
      length(aws_route.west_api_to_east_db) == 4 &&
      length(aws_route.east_db_to_west_api) == 4 &&
      length(aws_route.west_db_to_east_api) == 4
    )
    error_message = "Both API and database subnet pairs need two-way, cross-Region connectivity."
  }

  assert {
    condition = (
      aws_rds_global_cluster.checkout.storage_encrypted &&
      aws_rds_cluster.east.storage_encrypted &&
      aws_rds_cluster.west.storage_encrypted &&
      alltrue([for instance in concat(aws_rds_cluster_instance.east, aws_rds_cluster_instance.west) : !instance.publicly_accessible]) &&
      length(aws_rds_cluster_instance.east) == 2 &&
      length(aws_rds_cluster_instance.west) == 2
    )
    error_message = "Both Regions need encrypted, private Aurora clusters with two instances by default."
  }

  assert {
    condition = (
      aws_arcregionswitch_plan.checkout.recovery_approach == "activePassive" &&
      aws_arcregionswitch_plan.checkout.workflow[0].step[0].global_aurora_config[0].behavior == "failover" &&
      aws_arcregionswitch_plan.checkout.workflow[1].step[0].global_aurora_config[0].behavior == "switchoverOnly" &&
      aws_arcregionswitch_plan.checkout.triggers[0].target_region == "us-west-2" &&
      aws_cloudwatch_metric_alarm.full_outage.treat_missing_data == "notBreaching"
    )
    error_message = "The triggered plan must recover West, and the return path must use a planned switchover."
  }
}

run "manual_only_writer" {
  command = plan
  variables {
    automatic_writer_failover = false
  }
  assert {
    condition     = length(aws_arcregionswitch_plan.checkout.triggers) == 0
    error_message = "Disabling automation must remove the alarm trigger."
  }
}

run "delegated_shop_zone" {
  command = plan
  variables {
    shop_hostname = "shop.akuphecloud.com"
  }
  override_data {
    target = data.aws_route53_zone.public
    values = { name = "shop.akuphecloud.com", private_zone = false }
  }

  assert {
    condition = (
      alltrue([for record in aws_route53_record.shop : record.type == "A" && length(record.alias) == 1 && one(record.alias).evaluate_target_health]) &&
      aws_route53_record.shop["east"].name == "shop.akuphecloud.com" &&
      aws_route53_record.shop["east"].failover_routing_policy[0].type == "PRIMARY" &&
      aws_route53_record.shop["west"].failover_routing_policy[0].type == "SECONDARY" &&
      aws_route53_record.regional["west"].name == "west.shop.akuphecloud.com"
    )
    error_message = "The exact delegated shop name needs primary and secondary ALB aliases, with independent regional probe records."
  }
}

run "managed_github_workflows" {
  command = plan
  variables {
    publish_lab_config    = true
    workload_boundary_arn = "arn:aws:iam::123456789012:policy/northline-test-workload-boundary"
  }

  assert {
    condition = (
      aws_ssm_parameter.lab_config[0].name == "/northline-test/lab-config" &&
      data.aws_secretsmanager_secret.checkout_code[0].name == "northline-test/checkout-code" &&
      length(aws_iam_role_policy.workflow_settings) == 2 &&
      alltrue([for role in aws_iam_role.github : role.permissions_boundary == var.workload_boundary_arn]) &&
      aws_iam_role.probe.permissions_boundary == var.workload_boundary_arn &&
      aws_iam_role.arc.permissions_boundary == var.workload_boundary_arn
    )
    error_message = "Managed workflows must publish configuration and use bounded roles to read it."
  }
}
