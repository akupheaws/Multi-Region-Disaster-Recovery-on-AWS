module "east" {
  source                = "./modules/region"
  name                  = "${var.prefix}-east"
  prefix                = var.prefix
  region                = local.east_region
  vpc_cidr              = local.east_vpc
  peer_cidr             = local.west_vpc
  certificate_arn       = aws_acm_certificate_validation.east.certificate_arn
  writer_endpoint       = data.aws_rds_global_cluster.writer.endpoint
  database_name         = local.database
  runtime_secret_arn    = data.aws_secretsmanager_secret.runtime_east.arn
  admin_secret_arn      = data.aws_secretsmanager_secret.admin.arn
  database_admin        = local.admin_name
  write_access_sha256   = trimspace(var.write_access_sha256)
  workload_boundary_arn = var.workload_boundary_arn
}

module "west" {
  source                = "./modules/region"
  providers             = { aws = aws.west }
  name                  = "${var.prefix}-west"
  prefix                = var.prefix
  region                = local.west_region
  vpc_cidr              = local.west_vpc
  peer_cidr             = local.east_vpc
  certificate_arn       = aws_acm_certificate_validation.west.certificate_arn
  writer_endpoint       = data.aws_rds_global_cluster.writer.endpoint
  database_name         = local.database
  runtime_secret_arn    = data.aws_secretsmanager_secret.runtime_west.arn
  database_admin        = local.admin_name
  write_access_sha256   = trimspace(var.write_access_sha256)
  workload_boundary_arn = var.workload_boundary_arn
}

resource "aws_vpc_peering_connection" "east_west" {
  vpc_id      = module.east.vpc_id
  peer_vpc_id = module.west.vpc_id
  peer_region = local.west_region
  auto_accept = false
  tags        = { Name = "${var.prefix}-east-west" }
}

resource "aws_vpc_peering_connection_accepter" "west" {
  provider                  = aws.west
  vpc_peering_connection_id = aws_vpc_peering_connection.east_west.id
  auto_accept               = true
  tags                      = { Name = "${var.prefix}-east-west" }
}

locals {
  peer_routes = {
    for pair in setproduct(["a", "b"], [0, 1]) : "${pair[0]}-${pair[1]}" => {
      zone  = pair[0]
      index = pair[1]
    }
  }
}

resource "aws_route" "east_api_to_west_db" {
  for_each                  = local.peer_routes
  route_table_id            = module.east.api_route_table_ids[each.value.zone]
  destination_cidr_block    = cidrsubnet(local.west_vpc, 8, 48 + each.value.index)
  vpc_peering_connection_id = aws_vpc_peering_connection_accepter.west.id
}

resource "aws_route" "west_db_to_east_api" {
  provider                  = aws.west
  for_each                  = local.peer_routes
  route_table_id            = module.west.db_route_table_ids[each.value.zone]
  destination_cidr_block    = cidrsubnet(local.east_vpc, 8, 32 + each.value.index)
  vpc_peering_connection_id = aws_vpc_peering_connection_accepter.west.id
}

resource "aws_route" "west_api_to_east_db" {
  provider                  = aws.west
  for_each                  = local.peer_routes
  route_table_id            = module.west.api_route_table_ids[each.value.zone]
  destination_cidr_block    = cidrsubnet(local.east_vpc, 8, 48 + each.value.index)
  vpc_peering_connection_id = aws_vpc_peering_connection_accepter.west.id
}

resource "aws_route" "east_db_to_west_api" {
  for_each                  = local.peer_routes
  route_table_id            = module.east.db_route_table_ids[each.value.zone]
  destination_cidr_block    = cidrsubnet(local.west_vpc, 8, 32 + each.value.index)
  vpc_peering_connection_id = aws_vpc_peering_connection_accepter.west.id
}

resource "aws_vpc_peering_connection_options" "east" {
  vpc_peering_connection_id = aws_vpc_peering_connection_accepter.west.id
  requester {
    allow_remote_vpc_dns_resolution = true
  }
}

resource "aws_vpc_peering_connection_options" "west" {
  provider                  = aws.west
  vpc_peering_connection_id = aws_vpc_peering_connection_accepter.west.id
  accepter {
    allow_remote_vpc_dns_resolution = true
  }
}
