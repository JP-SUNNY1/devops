variable "aws_region" {
  description = "AWS region for the shared resources."
  type        = string
  default     = "us-east-1"
}

variable "project" {
  description = "Project name, used as a prefix for resource names and as a tag."
  type        = string
  default     = "devops-task"
}

variable "ecr_repository_name" {
  description = "Name of the ECR repository that stores the application image."
  type        = string
  default     = "devops-task/go"
}

variable "image_retention_count" {
  description = "How many tagged images to keep in ECR before the oldest are expired."
  type        = number
  default     = 30

  validation {
    condition     = var.image_retention_count >= 5
    error_message = "Keep at least 5 images so there is always something to roll back to."
  }
}

variable "github_repository" {
  description = "GitHub repository (owner/name) whose Actions workflows may deploy. Leave empty to skip creating the GitHub OIDC provider and deploy role."
  type        = string
  default     = ""

  validation {
    condition     = var.github_repository == "" || can(regex("^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$", var.github_repository))
    error_message = "github_repository must look like owner/name."
  }
}

variable "github_deploy_environments" {
  description = "GitHub Actions environments whose jobs may assume the deploy role."
  type        = list(string)
  default     = ["staging", "production"]
}

variable "github_release_branch" {
  description = "Branch whose jobs may assume the deploy role to push images."
  type        = string
  default     = "main"
}
