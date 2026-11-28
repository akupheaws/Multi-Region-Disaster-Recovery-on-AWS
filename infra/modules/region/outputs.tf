output "vpc_id" {
  value = aws_vpc.this.id
}

output "api_route_table_ids" {
  value = { for key in keys(local.zones) : key => aws_route_table.private["api-${key}"].id }
}

output "api_subnet_ids" {
  value = [for key in keys(local.zones) : aws_subnet.tier["api-${key}"].id]
}

output "api_security_group_id" {
  value = aws_security_group.tier["api"].id
}

output "db_route_table_ids" {
  value = { for key in keys(local.zones) : key => aws_route_table.private["db-${key}"].id }
}

output "db_subnet_ids" {
  value = [for key in keys(local.zones) : aws_subnet.tier["db-${key}"].id]
}

output "db_security_group_id" {
  value = aws_security_group.tier["db"].id
}

output "db_acl" {
  value = { id = aws_network_acl.db.id, arn = aws_network_acl.db.arn }
}

output "zone_names" {
  value = values(local.zone_names)
}

output "alb_dns" {
  value = aws_lb.this["public"].dns_name
}

output "alb_zone" {
  value = aws_lb.this["public"].zone_id
}

output "cluster" {
  value = { name = aws_ecs_cluster.this.name, arn = aws_ecs_cluster.this.arn }
}

output "listeners" {
  value = { public = aws_lb_listener.public.arn, internal = aws_lb_listener.internal.arn }
}

output "target_groups" {
  value = { for name, group in aws_lb_target_group.service : name => group.arn }
}

output "services" {
  value = { for name, service in aws_ecs_service.app : name => service.id }
}

output "repo_arns" {
  value = values(aws_ecr_repository.image)[*].arn
}

output "execution_role_arns" {
  value = values(aws_iam_role.task_execution)[*].arn
}

output "autoscaling_arns" {
  value = values(aws_appautoscaling_target.service)[*].arn
}
