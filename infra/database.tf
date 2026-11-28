data "aws_secretsmanager_secret" "admin" {
  name = "${var.prefix}/db-admin"
}

data "aws_secretsmanager_secret" "runtime_east" {
  name = "${var.prefix}/db-runtime"
}

data "aws_secretsmanager_secret" "runtime_west" {
  provider = aws.west
  name     = "${var.prefix}/db-runtime"
}

resource "aws_kms_key" "east" {
  description             = "${var.prefix} Aurora East storage"
  deletion_window_in_days = 7
  enable_key_rotation     = true
}

resource "aws_kms_key" "west" {
  provider                = aws.west
  description             = "${var.prefix} Aurora West storage"
  deletion_window_in_days = 7
  enable_key_rotation     = true
}

resource "aws_db_subnet_group" "east" {
  name       = "${var.prefix}-east-db"
  subnet_ids = module.east.db_subnet_ids
}

resource "aws_db_subnet_group" "west" {
  provider   = aws.west
  name       = "${var.prefix}-west-db"
  subnet_ids = module.west.db_subnet_ids
}

resource "aws_rds_global_cluster" "checkout" {
  global_cluster_identifier = "${var.prefix}-global"
  engine                    = "aurora-postgresql"
  engine_version            = var.aurora_engine_version
  engine_lifecycle_support  = "open-source-rds-extended-support-disabled"
  storage_encrypted         = true
  force_destroy             = true
}

resource "aws_rds_cluster" "east" {
  cluster_identifier              = "${var.prefix}-east"
  global_cluster_identifier       = aws_rds_global_cluster.checkout.id
  engine                          = aws_rds_global_cluster.checkout.engine
  engine_version                  = var.aurora_engine_version
  database_name                   = local.database
  master_username                 = local.admin_name
  master_password_wo              = var.db_admin_password
  master_password_wo_version      = 1
  storage_encrypted               = true
  kms_key_id                      = aws_kms_key.east.arn
  db_subnet_group_name            = aws_db_subnet_group.east.name
  vpc_security_group_ids          = [module.east.db_security_group_id]
  backup_retention_period         = 7
  skip_final_snapshot             = true
  enabled_cloudwatch_logs_exports = ["postgresql"]
  copy_tags_to_snapshot           = true

  serverlessv2_scaling_configuration {
    min_capacity = 0.5
    max_capacity = 4
  }

  lifecycle {
    # Aurora, through the global cluster, manages roles and the shared engine version.
    ignore_changes = [replication_source_identifier, engine_version]
  }
}

resource "aws_rds_cluster_instance" "east" {
  count                      = var.db_instances_per_region
  identifier                 = "${var.prefix}-east-${count.index + 1}"
  cluster_identifier         = aws_rds_cluster.east.id
  engine                     = aws_rds_cluster.east.engine
  instance_class             = "db.serverless"
  availability_zone          = module.east.zone_names[count.index]
  publicly_accessible        = false
  auto_minor_version_upgrade = false
}

resource "aws_rds_cluster" "west" {
  provider                        = aws.west
  cluster_identifier              = "${var.prefix}-west"
  global_cluster_identifier       = aws_rds_global_cluster.checkout.id
  source_region                   = local.east_region
  engine                          = aws_rds_global_cluster.checkout.engine
  engine_version                  = var.aurora_engine_version
  storage_encrypted               = true
  kms_key_id                      = aws_kms_key.west.arn
  db_subnet_group_name            = aws_db_subnet_group.west.name
  vpc_security_group_ids          = [module.west.db_security_group_id]
  backup_retention_period         = 7
  skip_final_snapshot             = true
  enabled_cloudwatch_logs_exports = ["postgresql"]
  copy_tags_to_snapshot           = true

  serverlessv2_scaling_configuration {
    min_capacity = 0.5
    max_capacity = 4
  }

  lifecycle {
    ignore_changes = [replication_source_identifier, engine_version]
  }
  depends_on = [aws_rds_cluster_instance.east]
}

resource "aws_rds_cluster_instance" "west" {
  provider                   = aws.west
  count                      = var.db_instances_per_region
  identifier                 = "${var.prefix}-west-${count.index + 1}"
  cluster_identifier         = aws_rds_cluster.west.id
  engine                     = aws_rds_cluster.west.engine
  instance_class             = "db.serverless"
  availability_zone          = module.west.zone_names[count.index]
  publicly_accessible        = false
  auto_minor_version_upgrade = false
}

data "aws_rds_global_cluster" "writer" {
  identifier = aws_rds_global_cluster.checkout.id
  depends_on = [aws_rds_cluster_instance.east, aws_rds_cluster_instance.west]
}
