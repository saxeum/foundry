variable "aws_region" {
  description = "AWS region for the VPC."
  type        = string
  default     = "ap-southeast-2"
}

variable "project" {
  description = "Platform prefix for names and tags."
  type        = string
  default     = "foundry"
}

variable "vpc_cidr" {
  description = "CIDR for the foundry VPC. Must not overlap an existing VPC; 10.42.0.0/16 belonged to the legacy platform, 10.20.0.0/16 is foundry's."
  type        = string
  default     = "10.20.0.0/16"

  validation {
    condition     = can(cidrhost(var.vpc_cidr, 0))
    error_message = "vpc_cidr must be a valid CIDR block."
  }
}
