data "aws_route53_zone" "public" {
  zone_id      = var.hosted_zone_id
  private_zone = false
}

locals {
  public_zone_name = trimsuffix(data.aws_route53_zone.public.name, ".")
  shop_at_apex     = var.shop_hostname == local.public_zone_name
}

resource "aws_acm_certificate" "east" {
  domain_name               = var.shop_hostname
  subject_alternative_names = [local.east_host, local.west_host]
  validation_method         = "DNS"
  lifecycle {
    create_before_destroy = true
    precondition {
      condition = !data.aws_route53_zone.public.private_zone && (
        local.shop_at_apex || endswith(var.shop_hostname, ".${local.public_zone_name}")
      )
      error_message = "Use a hostname at or below the authoritative public hosted zone."
    }
  }
}

resource "aws_acm_certificate" "west" {
  provider                  = aws.west
  domain_name               = var.shop_hostname
  subject_alternative_names = [local.east_host, local.west_host]
  validation_method         = "DNS"
  lifecycle {
    create_before_destroy = true
  }
}

resource "aws_route53_record" "certificate" {
  for_each = local.public_names
  zone_id  = var.hosted_zone_id
  ttl      = 60
  type     = "CNAME"
  name     = one([for entry in aws_acm_certificate.east.domain_validation_options : entry.resource_record_name if entry.domain_name == each.key])
  records  = [one([for entry in aws_acm_certificate.east.domain_validation_options : entry.resource_record_value if entry.domain_name == each.key])]
}

resource "aws_acm_certificate_validation" "east" {
  certificate_arn         = aws_acm_certificate.east.arn
  validation_record_fqdns = values(aws_route53_record.certificate)[*].fqdn
}

resource "aws_acm_certificate_validation" "west" {
  provider                = aws.west
  certificate_arn         = aws_acm_certificate.west.arn
  validation_record_fqdns = values(aws_route53_record.certificate)[*].fqdn
}

locals {
  dns_targets = {
    east = { name = local.east_host, dns = module.east.alb_dns, zone = module.east.alb_zone, role = "PRIMARY" }
    west = { name = local.west_host, dns = module.west.alb_dns, zone = module.west.alb_zone, role = "SECONDARY" }
  }
}

resource "aws_route53_record" "regional" {
  for_each = local.dns_targets
  zone_id  = var.hosted_zone_id
  name     = each.value.name
  type     = "A"
  alias {
    name                   = each.value.dns
    zone_id                = each.value.zone
    evaluate_target_health = false
  }
}

resource "aws_route53_health_check" "storefront" {
  for_each          = local.dns_targets
  fqdn              = aws_route53_record.regional[each.key].fqdn
  port              = 443
  type              = "HTTPS"
  enable_sni        = true
  resource_path     = "/traffic-ready"
  failure_threshold = 3
  request_interval  = 10
  tags              = { Name = "${var.prefix}-${each.key}-traffic" }
}

resource "aws_route53_record" "shop" {
  for_each        = local.dns_targets
  zone_id         = var.hosted_zone_id
  name            = var.shop_hostname
  type            = local.shop_at_apex ? "A" : "CNAME"
  ttl             = local.shop_at_apex ? null : 30
  set_identifier  = each.key
  records         = local.shop_at_apex ? null : [aws_route53_record.regional[each.key].fqdn]
  health_check_id = aws_route53_health_check.storefront[each.key].id
  failover_routing_policy {
    type = each.value.role
  }
  dynamic "alias" {
    for_each = local.shop_at_apex ? [each.value] : []
    content {
      name                   = alias.value.dns
      zone_id                = alias.value.zone
      evaluate_target_health = true
    }
  }
}
