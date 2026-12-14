# --- identity -----------------------------------------------------------------

variable "project" {
  description = "Project name, used as a prefix for resource names and as a tag."
  type        = string
  default     = "devops-task"
}

variable "environment" {
  description = "Deployment environment. Drives resource names, tags and the app's APP_ENV."
  type        = string

  validation {
    condition     = contains(["staging", "production"], var.environment)
    error_message = "environment must be staging or production."
  }
}

variable "aws_region" {
  description = "AWS region to deploy into."
  type        = string
  default     = "us-east-1"
}

# --- network --------------------------------------------------------------------

variable "vpc_id" {
  description = "VPC to deploy into. Leave null to use the account's default VPC."
  type        = string
  default     = null
}

variable "subnet_id" {
  description = "Subnet for the instance. Leave null to use the first subnet of the VPC."
  type        = string
  default     = null
}

variable "allowed_ingress_cidrs" {
  description = "IPv4 CIDR blocks allowed to reach the application port."
  type        = list(string)

  validation {
    condition     = length(var.allowed_ingress_cidrs) > 0 && alltrue([for c in var.allowed_ingress_cidrs : can(cidrhost(c, 0))])
    error_message = "allowed_ingress_cidrs must be a non-empty list of valid CIDR blocks."
  }
}

# --- compute ---------------------------------------------------------------------

variable "instance_type" {
  description = "EC2 instance type."
  type        = string
  default     = "t3.micro"
}

variable "ami_id" {
  description = "AMI to launch. Leave null to use the latest Amazon Linux 2023 AMI published by AWS."
  type        = string
  default     = null
}

variable "root_volume_size_gb" {
  description = "Size of the encrypted root volume in GiB."
  type        = number
  default     = 30

  validation {
    condition     = var.root_volume_size_gb >= 30
    error_message = "Amazon Linux 2023 needs a root volume of at least 30 GiB."
  }
}

variable "enable_detailed_monitoring" {
  description = "Enable 1-minute EC2 CloudWatch metrics (costs extra; worthwhile in production)."
  type        = bool
  default     = false
}

# --- application -------------------------------------------------------------------

variable "app_port" {
  description = "Port the application listens on and the only port the security group opens."
  type        = number
  default     = 8080

  validation {
    condition     = var.app_port >= 1024 && var.app_port <= 65535
    error_message = "app_port must be an unprivileged port (1024-65535); the container runs as non-root."
  }
}

variable "ecr_repository_name" {
  description = "ECR repository (created by the shared stack) that holds the application image."
  type        = string
  default     = "devops-task/go"
}

variable "initial_image_tag" {
  description = "Image tag started on first boot. Later releases are rolled out by the CD pipeline, not by Terraform."
  type        = string
}

variable "log_level" {
  description = "Application log level."
  type        = string
  default     = "info"

  validation {
    condition     = contains(["debug", "info", "warn", "error"], var.log_level)
    error_message = "log_level must be one of debug, info, warn, error."
  }
}

variable "log_retention_days" {
  description = "How long CloudWatch keeps the application's logs."
  type        = number

  validation {
    condition     = contains([1, 3, 5, 7, 14, 30, 60, 90, 120, 150, 180, 365, 400, 545, 731], var.log_retention_days)
    error_message = "log_retention_days must be a retention period CloudWatch Logs supports (for example 7, 14, 30, 90, 365)."
  }
}
