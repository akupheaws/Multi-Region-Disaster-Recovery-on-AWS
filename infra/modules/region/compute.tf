locals {
  services = {
    storefront = { port = 3000, tier = "web", upstream = "public" }
    checkout   = { port = 8080, tier = "api", upstream = "internal" }
  }
  roles = merge(
    { storefront = { image = "storefront", secrets = [] } },
    { checkout = { image = "checkout", secrets = [var.runtime_secret_arn] } },
    var.admin_secret_arn == null ? {} : {
      bootstrap = { image = "checkout", secrets = [var.runtime_secret_arn, var.admin_secret_arn] }
    }
  )
  environment = {
    storefront = {
      LAB_REGION            = var.region
      LAB_REQUIRE_WRITE_KEY = "1"
      LAB_WRITE_KEY_SHA256  = var.write_access_sha256
      CHECKOUT_API_ORIGIN   = "http://${aws_lb.this["internal"].dns_name}"
    }
    checkout = {
      LAB_REGION       = var.region
      CHECKOUT_DB_HOST = var.writer_endpoint
      CHECKOUT_DB_NAME = var.database_name
    }
    bootstrap = {
      CHECKOUT_DB_HOST = var.writer_endpoint
      CHECKOUT_DB_NAME = var.database_name
      CHECKOUT_DB_USER = var.database_admin
    }
  }
  secrets = {
    storefront = {}
    checkout   = { CHECKOUT_DB_PASSWORD = var.runtime_secret_arn }
    bootstrap = {
      CHECKOUT_DB_PASSWORD      = var.admin_secret_arn
      CHECKOUT_RUNTIME_PASSWORD = var.runtime_secret_arn
    }
  }
}

resource "aws_lb" "this" {
  for_each                   = { public = "public", internal = "web" }
  name                       = "${var.name}-${each.key}"
  internal                   = each.key == "internal"
  load_balancer_type         = "application"
  drop_invalid_header_fields = true
  security_groups            = [aws_security_group.tier["${each.key}-alb"].id]
  subnets                    = [for key in keys(local.zones) : aws_subnet.tier["${each.value}-${key}"].id]
  depends_on                 = [aws_route_table_association.this, aws_route.internet]
}

resource "aws_lb_target_group" "service" {
  for_each             = local.services
  name                 = "${var.name}-${each.key}"
  port                 = each.value.port
  protocol             = "HTTP"
  target_type          = "ip"
  vpc_id               = aws_vpc.this.id
  deregistration_delay = 15

  health_check {
    path                = "/healthz"
    matcher             = "200"
    interval            = 15
    timeout             = 5
    healthy_threshold   = 2
    unhealthy_threshold = 2
  }
}

resource "aws_lb_listener" "public" {
  load_balancer_arn = aws_lb.this["public"].arn
  port              = 443
  protocol          = "HTTPS"
  ssl_policy        = "ELBSecurityPolicy-TLS13-1-2-2021-06"
  certificate_arn   = var.certificate_arn

  default_action {
    type             = "forward"
    target_group_arn = aws_lb_target_group.service["storefront"].arn
  }
}

resource "aws_lb_listener" "internal" {
  load_balancer_arn = aws_lb.this["internal"].arn
  port              = 80
  protocol          = "HTTP"

  default_action {
    type             = "forward"
    target_group_arn = aws_lb_target_group.service["checkout"].arn
  }
}

resource "aws_ecr_repository" "image" {
  for_each             = local.services
  name                 = "${var.prefix}/${each.key}"
  image_tag_mutability = "IMMUTABLE"
  force_delete         = true
  image_scanning_configuration {
    scan_on_push = true
  }
}

resource "aws_cloudwatch_log_group" "task" {
  for_each          = local.roles
  name              = "/ecs/${var.name}/${each.key}"
  retention_in_days = 14
}

resource "aws_iam_role" "task_execution" {
  for_each             = local.roles
  name                 = "${var.name}-${each.key}-exec"
  permissions_boundary = var.workload_boundary_arn
  assume_role_policy = jsonencode({
    Version   = "2012-10-17"
    Statement = [{ Effect = "Allow", Action = "sts:AssumeRole", Principal = { Service = "ecs-tasks.amazonaws.com" } }]
  })
}

resource "aws_iam_role_policy" "task_execution" {
  for_each = local.roles
  role     = aws_iam_role.task_execution[each.key].name
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = concat([
      { Effect = "Allow", Action = ["ecr:GetAuthorizationToken"], Resource = "*" },
      {
        Effect   = "Allow",
        Action   = ["ecr:BatchCheckLayerAvailability", "ecr:GetDownloadUrlForLayer", "ecr:BatchGetImage"],
        Resource = aws_ecr_repository.image[each.value.image].arn
      },
      {
        Effect   = "Allow",
        Action   = ["logs:CreateLogStream", "logs:PutLogEvents"],
        Resource = "${aws_cloudwatch_log_group.task[each.key].arn}:*"
      }
      ], length(each.value.secrets) == 0 ? [] : [
      { Effect = "Allow", Action = ["secretsmanager:GetSecretValue"], Resource = each.value.secrets }
    ])
  })
}

resource "aws_ecs_cluster" "this" {
  name = var.name
}

resource "aws_ecs_task_definition" "template" {
  for_each = local.roles
  family   = "${var.name}-${each.key}-base"
  cpu      = 256
  memory   = 512

  execution_role_arn       = aws_iam_role.task_execution[each.key].arn
  network_mode             = "awsvpc"
  requires_compatibilities = ["FARGATE"]
  runtime_platform {
    cpu_architecture        = "X86_64"
    operating_system_family = "LINUX"
  }

  container_definitions = jsonencode([{
    name                   = each.key
    image                  = "${aws_ecr_repository.image[each.value.image].repository_url}:unreleased"
    essential              = true
    readonlyRootFilesystem = true
    environment            = [for name, value in local.environment[each.key] : { name = name, value = value }]
    secrets                = [for name, value in local.secrets[each.key] : { name = name, valueFrom = value }]
    logConfiguration = {
      logDriver = "awslogs"
      options = {
        awslogs-group         = aws_cloudwatch_log_group.task[each.key].name
        awslogs-region        = var.region
        awslogs-stream-prefix = "task"
      }
    }
    command = each.key == "bootstrap" ? ["node", "bootstrap.mjs"] : null
    portMappings = each.key == "bootstrap" ? [] : [
      { containerPort = local.services[each.key].port, protocol = "tcp" }
    ]
  }])
  depends_on = [aws_iam_role_policy.task_execution]
}

resource "aws_ecs_service" "app" {
  for_each                           = local.services
  name                               = "${var.name}-${each.key}"
  cluster                            = aws_ecs_cluster.this.id
  task_definition                    = aws_ecs_task_definition.template[each.key].arn
  desired_count                      = 0
  launch_type                        = "FARGATE"
  platform_version                   = "1.4.0"
  availability_zone_rebalancing      = "ENABLED"
  health_check_grace_period_seconds  = 30
  deployment_minimum_healthy_percent = 100
  deployment_maximum_percent         = 200

  deployment_circuit_breaker {
    enable   = true
    rollback = true
  }

  network_configuration {
    subnets         = [for key in keys(local.zones) : aws_subnet.tier["${each.value.tier}-${key}"].id]
    security_groups = [aws_security_group.tier[each.value.tier].id]
  }
  load_balancer {
    target_group_arn = aws_lb_target_group.service[each.key].arn
    container_name   = each.key
    container_port   = each.value.port
  }

  lifecycle {
    ignore_changes = [task_definition, desired_count]
  }
  depends_on = [aws_lb_listener.public, aws_lb_listener.internal, aws_route.nat]
}

resource "aws_appautoscaling_target" "service" {
  for_each           = local.services
  min_capacity       = 0
  max_capacity       = 6
  resource_id        = "service/${aws_ecs_cluster.this.name}/${aws_ecs_service.app[each.key].name}"
  scalable_dimension = "ecs:service:DesiredCount"
  service_namespace  = "ecs"

  # The first release raises the floor to two, after the real images exist.
  lifecycle {
    ignore_changes = [min_capacity]
  }
}

resource "aws_appautoscaling_policy" "cpu" {
  for_each           = local.services
  name               = "${var.name}-${each.key}-cpu"
  policy_type        = "TargetTrackingScaling"
  resource_id        = aws_appautoscaling_target.service[each.key].resource_id
  scalable_dimension = aws_appautoscaling_target.service[each.key].scalable_dimension
  service_namespace  = aws_appautoscaling_target.service[each.key].service_namespace
  target_tracking_scaling_policy_configuration {
    target_value       = 60
    scale_in_cooldown  = 120
    scale_out_cooldown = 30
    predefined_metric_specification {
      predefined_metric_type = "ECSServiceAverageCPUUtilization"
    }
  }
}
