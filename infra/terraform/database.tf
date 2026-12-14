locals {
  europe = { for k, s in var.sites : k => s if contains(["eu", "dr"], k) }
}

resource "aws_db_subnet_group" "db" {
  for_each   = local.europe
  region     = each.value.region
  name       = "${local.name}-${each.key}"
  subnet_ids = local.subnets[each.key]
}

resource "aws_security_group" "db" {
  for_each = local.europe
  region   = each.value.region
  name     = "${local.name}-postgres"
  vpc_id   = aws_vpc.site[each.key].id
  ingress {
    from_port       = 5432
    to_port         = 5432
    protocol        = "tcp"
    security_groups = [aws_eks_cluster.site[each.key].vpc_config[0].cluster_security_group_id]
  }
}

resource "aws_rds_global_cluster" "postgres" {
  count                     = local.prod ? 1 : 0
  global_cluster_identifier = local.name
  engine                    = "aurora-postgresql"
  engine_version            = "17.6"
  storage_encrypted         = true
}

resource "aws_rds_cluster_parameter_group" "primary" {
  name   = "${local.name}-primary"
  family = "aurora-postgresql17"
  dynamic "parameter" {
    for_each = local.prod ? [240] : []
    content {
      name         = "rds.global_db_rpo"
      value        = tostring(parameter.value)
      apply_method = "immediate"
    }
  }
}

resource "aws_rds_cluster" "primary" {
  cluster_identifier              = "${local.name}-eu"
  global_cluster_identifier       = local.prod ? aws_rds_global_cluster.postgres[0].id : null
  engine                          = "aurora-postgresql"
  engine_version                  = "17.6"
  db_cluster_parameter_group_name = aws_rds_cluster_parameter_group.primary.name
  master_username                 = "monitor_admin"
  master_password                 = var.master_password
  storage_encrypted               = true
  db_subnet_group_name            = aws_db_subnet_group.db["eu"].name
  vpc_security_group_ids          = [aws_security_group.db["eu"].id]
  backup_retention_period         = var.backup_days
  preferred_backup_window         = "01:00-02:00"
  deletion_protection             = local.prod
  final_snapshot_identifier       = "${local.name}-eu-final"
}

resource "aws_rds_cluster_instance" "primary" {
  count               = var.db_instances
  identifier          = "${local.name}-eu-${count.index}"
  cluster_identifier  = aws_rds_cluster.primary.id
  engine              = aws_rds_cluster.primary.engine
  instance_class      = var.db_class
  availability_zone   = aws_subnet.private["eu-${count.index}"].availability_zone
  publicly_accessible = false
}

resource "aws_rds_cluster" "standby" {
  count                     = local.prod ? 1 : 0
  region                    = var.sites["dr"].region
  cluster_identifier        = "${local.name}-dr"
  global_cluster_identifier = aws_rds_global_cluster.postgres[0].id
  engine                    = "aurora-postgresql"
  engine_version            = "17.6"
  storage_encrypted         = true
  source_region             = var.sites.eu.region
  kms_key_id                = data.aws_kms_key.dr[0].arn
  db_subnet_group_name      = aws_db_subnet_group.db["dr"].name
  vpc_security_group_ids    = [aws_security_group.db["dr"].id]
  backup_retention_period   = var.backup_days
  preferred_backup_window   = "03:00-04:00"
  deletion_protection       = true
  final_snapshot_identifier = "${local.name}-dr-final"
  depends_on                = [aws_rds_cluster_instance.primary]
}

data "aws_kms_key" "dr" {
  count  = local.prod ? 1 : 0
  region = var.sites["dr"].region
  key_id = "alias/aws/rds"
}

resource "aws_rds_cluster_instance" "standby" {
  count               = local.prod ? 1 : 0
  region              = var.sites["dr"].region
  identifier          = "${local.name}-dr-0"
  cluster_identifier  = aws_rds_cluster.standby[0].id
  engine              = aws_rds_cluster.standby[0].engine
  instance_class      = var.db_class
  availability_zone   = aws_subnet.private["dr-0"].availability_zone
  publicly_accessible = false
}

output "database_endpoints" {
  value = concat([aws_rds_cluster.primary.endpoint], aws_rds_cluster.standby[*].endpoint)
}
