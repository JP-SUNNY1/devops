output "ecr_repository_name" {
  description = "Name of the application image repository."
  value       = aws_ecr_repository.app.name
}

output "ecr_repository_url" {
  description = "Address to push the application image to."
  value       = aws_ecr_repository.app.repository_url
}

output "ecr_registry_id" {
  description = "AWS account id that owns the registry."
  value       = aws_ecr_repository.app.registry_id
}

output "github_deploy_role_arn" {
  description = "Role GitHub Actions assumes through OIDC (empty when github_repository is not set). Store it as the AWS_ROLE_ARN repository variable."
  value       = try(aws_iam_role.github_deploy[0].arn, "")
}
