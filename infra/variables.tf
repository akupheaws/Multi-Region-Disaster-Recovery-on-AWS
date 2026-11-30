variable "account_id" {
  type        = string
  description = "AWS sandbox account ID. Both regional providers allow only this account."
  validation {
    condition     = can(regex("^[0-9]{12}$", var.account_id))
    error_message = "Use a 12-digit AWS account ID."
  }
}

variable "prefix" {
  type        = string
  description = "Unique prefix for this dedicated AWS lab."
  default     = "northline-aws"
  validation {
    condition     = can(regex("^[a-z][a-z0-9-]{2,15}[a-z0-9]$", var.prefix))
    error_message = "Use 4–17 lowercase characters, starting with a letter and ending with a letter or digit."
  }
}

variable "shop_hostname" {
  type        = string
  description = "Storefront hostname at or below an existing public Route 53 zone in this account."
  validation {
    condition     = can(regex("^([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\\.)+[a-z]{2,63}$", var.shop_hostname))
    error_message = "Use a lowercase DNS name with at least two labels and no trailing dot."
  }
}

variable "hosted_zone_id" {
  type        = string
  description = "ID of the existing public Route 53 zone authoritative for the lab hostname."
}

variable "aurora_engine_version" {
  type        = string
  description = "Exact Aurora PostgreSQL engine version available in both regions."
  validation {
    condition     = can(regex("^16\\.[0-9]+(\\.[0-9]+)?$", var.aurora_engine_version))
    error_message = "Choose an Aurora PostgreSQL 16 engine version supported in both Regions."
  }
}

variable "write_access_sha256" {
  type        = string
  description = "SHA-256 digest of the lab checkout code."
  validation {
    condition     = can(regex("^[0-9a-f]{64}$", trimspace(var.write_access_sha256)))
    error_message = "Use a lowercase 64-character SHA-256 hex digest."
  }
}

variable "github_repository_subject" {
  type        = string
  description = "Exact GitHub OIDC repository segment, normally OWNER@OWNER_ID/REPO@REPO_ID."
  validation {
    condition     = can(regex("^[A-Za-z0-9_.-]+@[0-9]+/[A-Za-z0-9_.-]+@[0-9]+$", var.github_repository_subject)) || can(regex("^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$", var.github_repository_subject))
    error_message = "Use OWNER@OWNER_ID/REPO@REPO_ID or the confirmed legacy OWNER/REPO form."
  }
}

variable "create_github_oidc_provider" {
  type        = bool
  description = "Create the account-level GitHub Actions OIDC provider when the account has none."
  default     = false
}

variable "workload_boundary_arn" {
  type        = string
  description = "IAM permissions boundary created during the one-time manual IAM setup."
  default     = null
}

variable "publish_lab_config" {
  type        = bool
  description = "Publish the non-secret lab settings to Systems Manager for GitHub Actions."
  default     = false
}

variable "automatic_writer_failover" {
  type        = bool
  description = "Enable alarm-driven, potentially lossy failover of this synthetic orders database."
  default     = true
}

variable "db_instances_per_region" {
  type        = number
  description = "Aurora Serverless v2 instances per Region. Two span distinct AZs."
  default     = 2
  validation {
    condition     = contains([1, 2], var.db_instances_per_region)
    error_message = "Use one or two Aurora instances per Region."
  }
}

variable "db_admin_password" {
  type        = string
  description = "Generated administrative database password passed ephemerally by scripts/tf.sh."
  sensitive   = true
  ephemeral   = true
}
