data "aws_availability_zones" "available" {
  state = "available"
  filter {
    name   = "zone-type"
    values = ["availability-zone"]
  }
}

locals {
  zones      = { a = 0, b = 1 }
  zone_names = { for key, index in local.zones : key => data.aws_availability_zones.available.names[index] }
  tiers      = { public = 0, web = 16, api = 32, db = 48 }
  subnets = merge([for tier, base in local.tiers : {
    for key, index in local.zones : "${tier}-${key}" => {
      tier = tier
      zone = key
      cidr = cidrsubnet(var.vpc_cidr, 8, base + index)
    }
  }]...)
  peer_api_cidrs = [for i in [0, 1] : cidrsubnet(var.peer_cidr, 8, 32 + i)]
}

resource "aws_vpc" "this" {
  cidr_block           = var.vpc_cidr
  enable_dns_support   = true
  enable_dns_hostnames = true
  tags                 = { Name = var.name }
}

resource "aws_internet_gateway" "this" {
  vpc_id = aws_vpc.this.id
  tags   = { Name = var.name }
}

resource "aws_subnet" "tier" {
  for_each          = local.subnets
  vpc_id            = aws_vpc.this.id
  availability_zone = local.zone_names[each.value.zone]
  cidr_block        = each.value.cidr
  tags              = { Name = "${var.name}-${each.key}", Tier = each.value.tier }
}

resource "aws_route_table" "public" {
  vpc_id = aws_vpc.this.id
  tags   = { Name = "${var.name}-public" }
}

resource "aws_route" "internet" {
  route_table_id         = aws_route_table.public.id
  destination_cidr_block = "0.0.0.0/0"
  gateway_id             = aws_internet_gateway.this.id
}

resource "aws_eip" "nat" {
  for_each = local.zones
  domain   = "vpc"
  tags     = { Name = "${var.name}-nat-${each.key}" }
}

resource "aws_nat_gateway" "this" {
  for_each      = local.zones
  allocation_id = aws_eip.nat[each.key].id
  subnet_id     = aws_subnet.tier["public-${each.key}"].id
  tags          = { Name = "${var.name}-${each.key}" }
  depends_on    = [aws_route.internet]
}

resource "aws_route_table" "private" {
  for_each = { for key, subnet in local.subnets : key => subnet if subnet.tier != "public" }
  vpc_id   = aws_vpc.this.id
  tags     = { Name = "${var.name}-${each.key}" }
}

resource "aws_route" "nat" {
  for_each               = { for key, subnet in local.subnets : key => subnet if contains(["web", "api"], subnet.tier) }
  route_table_id         = aws_route_table.private[each.key].id
  destination_cidr_block = "0.0.0.0/0"
  nat_gateway_id         = aws_nat_gateway.this[each.value.zone].id
}

resource "aws_route_table_association" "this" {
  for_each       = local.subnets
  subnet_id      = aws_subnet.tier[each.key].id
  route_table_id = each.value.tier == "public" ? aws_route_table.public.id : aws_route_table.private[each.key].id
}

# A dedicated ACL gives game day a reversible way to isolate only this lab's DB port.
resource "aws_network_acl" "db" {
  vpc_id     = aws_vpc.this.id
  subnet_ids = [for key in keys(local.zones) : aws_subnet.tier["db-${key}"].id]
  tags       = { Name = "${var.name}-db" }
}

resource "aws_network_acl_rule" "db_allow" {
  for_each       = { inbound = false, outbound = true }
  network_acl_id = aws_network_acl.db.id
  rule_number    = 100
  egress         = each.value
  protocol       = "-1"
  rule_action    = "allow"
  cidr_block     = "0.0.0.0/0"
}

resource "aws_security_group" "tier" {
  for_each    = toset(["public-alb", "web", "internal-alb", "api", "db"])
  name        = "${var.name}-${each.key}"
  description = "Northline lab ${each.key}"
  vpc_id      = aws_vpc.this.id
}

locals {
  private_flows = {
    web          = { source = "public-alb", port = 3000 }
    internal-alb = { source = "web", port = 80 }
    api          = { source = "internal-alb", port = 8080 }
    db           = { source = "api", port = 5432 }
  }
}

resource "aws_vpc_security_group_ingress_rule" "https" {
  security_group_id = aws_security_group.tier["public-alb"].id
  ip_protocol       = "tcp"
  from_port         = 443
  to_port           = 443
  cidr_ipv4         = "0.0.0.0/0"
}

resource "aws_vpc_security_group_ingress_rule" "local" {
  for_each                     = local.private_flows
  security_group_id            = aws_security_group.tier[each.key].id
  referenced_security_group_id = aws_security_group.tier[each.value.source].id
  ip_protocol                  = "tcp"
  from_port                    = each.value.port
  to_port                      = each.value.port
}

resource "aws_vpc_security_group_ingress_rule" "peer_db" {
  for_each          = toset(local.peer_api_cidrs)
  security_group_id = aws_security_group.tier["db"].id
  ip_protocol       = "tcp"
  from_port         = 5432
  to_port           = 5432
  cidr_ipv4         = each.key
}

resource "aws_vpc_security_group_egress_rule" "local" {
  for_each                     = local.private_flows
  security_group_id            = aws_security_group.tier[each.value.source].id
  referenced_security_group_id = aws_security_group.tier[each.key].id
  ip_protocol                  = "tcp"
  from_port                    = each.value.port
  to_port                      = each.value.port
}

resource "aws_vpc_security_group_egress_rule" "private_api" {
  for_each          = toset(["web", "api"])
  security_group_id = aws_security_group.tier[each.key].id
  ip_protocol       = "tcp"
  from_port         = 443
  to_port           = 443
  cidr_ipv4         = "0.0.0.0/0"
}

resource "aws_vpc_security_group_egress_rule" "peer_db" {
  for_each          = toset([for i in [0, 1] : cidrsubnet(var.peer_cidr, 8, 48 + i)])
  security_group_id = aws_security_group.tier["api"].id
  ip_protocol       = "tcp"
  from_port         = 5432
  to_port           = 5432
  cidr_ipv4         = each.key
}
