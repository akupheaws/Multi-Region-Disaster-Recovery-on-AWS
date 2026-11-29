terraform {
  required_providers {
    aws = { source = "hashicorp/aws" }
  }
}

variable "name" {
  type = string
}

variable "prefix" {
  type = string
}

variable "region" {
  type = string
}

variable "vpc_cidr" {
  type = string
}

variable "peer_cidr" {
  type = string
}

variable "certificate_arn" {
  type = string
}

variable "writer_endpoint" {
  type = string
}

variable "database_name" {
  type = string
}

variable "runtime_secret_arn" {
  type = string
}

variable "admin_secret_arn" {
  type    = string
  default = null
}

variable "database_admin" {
  type = string
}

variable "write_access_sha256" {
  type = string
}

variable "workload_boundary_arn" {
  type    = string
  default = null
}
