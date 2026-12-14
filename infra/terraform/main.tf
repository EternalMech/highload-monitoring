terraform {
  required_version = ">= 1.10.0"
  backend "s3" {}
  required_providers {
    aws = { source = "hashicorp/aws", version = "6.25.0" }
  }
}

provider "aws" {
  region = var.sites.eu.region
}

variable "env" { type = string }
variable "kubernetes_version" { type = string }
variable "db_class" { type = string }
variable "db_instances" { type = number }
variable "backup_days" { type = number }
variable "master_password" {
  type      = string
  sensitive = true
}

variable "sites" {
  type = map(object({
    region           = string
    cidr             = string
    zones            = number
    worker_zones     = number
    workers_per_zone = number
    instance         = string
    disk_gib         = number
  }))
}

locals {
  name = "monitor-${var.env}"
  prod = var.env == "prod"
  zones = merge([for k, s in var.sites : {
    for i in range(s.zones) : "${k}-${i}" => merge(s, { site = k, index = i })
  }]...)
  workers = { for k, z in local.zones : k => z if z.index < z.worker_zones }
}

data "aws_availability_zones" "az" {
  for_each         = var.sites
  region           = each.value.region
  state            = "available"
  exclude_zone_ids = each.value.region == "us-east-1" ? ["use1-az3"] : []
  filter {
    name   = "zone-type"
    values = ["availability-zone"]
  }
}

resource "aws_vpc" "site" {
  for_each             = var.sites
  region               = each.value.region
  cidr_block           = each.value.cidr
  enable_dns_hostnames = true
  enable_dns_support   = true
  tags                 = { Name = "${local.name}-${each.key}" }
}

resource "aws_internet_gateway" "igw" {
  for_each = var.sites
  region   = each.value.region
  vpc_id   = aws_vpc.site[each.key].id
}

resource "aws_subnet" "public" {
  for_each          = local.zones
  region            = each.value.region
  vpc_id            = aws_vpc.site[each.value.site].id
  availability_zone = data.aws_availability_zones.az[each.value.site].names[each.value.index]
  cidr_block        = cidrsubnet(each.value.cidr, 8, each.value.index)
  tags              = { "kubernetes.io/role/elb" = "1" }
}

resource "aws_subnet" "private" {
  for_each          = local.zones
  region            = each.value.region
  vpc_id            = aws_vpc.site[each.value.site].id
  availability_zone = aws_subnet.public[each.key].availability_zone
  cidr_block        = cidrsubnet(each.value.cidr, 4, each.value.index + 1)
  tags              = { "kubernetes.io/role/internal-elb" = "1" }
}

resource "aws_route_table" "public" {
  for_each = var.sites
  region   = each.value.region
  vpc_id   = aws_vpc.site[each.key].id
  route {
    cidr_block = "0.0.0.0/0"
    gateway_id = aws_internet_gateway.igw[each.key].id
  }
}

resource "aws_route_table_association" "public" {
  for_each       = local.zones
  region         = each.value.region
  route_table_id = aws_route_table.public[each.value.site].id
  subnet_id      = aws_subnet.public[each.key].id
}

resource "aws_eip" "nat" {
  for_each = local.workers
  region   = each.value.region
  domain   = "vpc"
}

resource "aws_nat_gateway" "nat" {
  for_each      = local.workers
  region        = each.value.region
  allocation_id = aws_eip.nat[each.key].id
  subnet_id     = aws_subnet.public[each.key].id
  depends_on    = [aws_internet_gateway.igw]
}

resource "aws_route_table" "private" {
  for_each = local.zones
  region   = each.value.region
  vpc_id   = aws_vpc.site[each.value.site].id
}

resource "aws_route" "egress" {
  for_each               = local.zones
  region                 = each.value.region
  route_table_id         = aws_route_table.private[each.key].id
  destination_cidr_block = "0.0.0.0/0"
  nat_gateway_id         = aws_nat_gateway.nat[local.prod ? each.key : "eu-0"].id
}

resource "aws_route_table_association" "private" {
  for_each       = local.zones
  region         = each.value.region
  route_table_id = aws_route_table.private[each.key].id
  subnet_id      = aws_subnet.private[each.key].id
}
