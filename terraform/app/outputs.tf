output "instance_id" {
  description = "ID of the application instance (the target of SSM Run Command)."
  value       = aws_instance.app.id
}

output "instance_public_ip" {
  description = "Public IP address of the instance."
  value       = aws_instance.app.public_ip
}

output "app_url" {
  description = "URL of the application."
  value       = "http://${coalesce(aws_instance.app.public_dns, aws_instance.app.public_ip, aws_instance.app.private_ip)}:${var.app_port}"
}

output "security_group_id" {
  description = "Security group attached to the instance."
  value       = aws_security_group.app.id
}

output "log_group_name" {
  description = "CloudWatch log group that receives the container's logs."
  value       = aws_cloudwatch_log_group.app.name
}

output "instance_role_arn" {
  description = "IAM role the instance runs as."
  value       = aws_iam_role.instance.arn
}

output "image_repository_url" {
  description = "ECR repository the instance pulls from."
  value       = data.aws_ecr_repository.app.repository_url
}
