terraform {
  required_version = ">= 1.11.0, < 2.0.0"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "6.69.1"
    }
  }

  backend "s3" {}
}

provider "aws" {
  region              = local.east_region
  allowed_account_ids = [var.account_id]
  default_tags {
    tags = local.tags
  }
}

provider "aws" {
  alias               = "west"
  region              = local.west_region
  allowed_account_ids = [var.account_id]
  default_tags {
    tags = local.tags
  }
}

locals {
  east_region  = "us-east-1"
  west_region  = "us-west-2"
  east_vpc     = "10.71.0.0/16"
  west_vpc     = "10.72.0.0/16"
  east_host    = "east.${var.shop_hostname}"
  west_host    = "west.${var.shop_hostname}"
  public_names = toset([var.shop_hostname, local.east_host, local.west_host])
  admin_name   = "northline_admin"
  database     = "checkout"
  tags = {
    Project     = var.prefix
    Environment = "lab"
    ManagedBy   = "Terraform"
  }
}
