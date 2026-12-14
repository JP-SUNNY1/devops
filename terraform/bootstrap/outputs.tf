output "state_bucket_name" {
  description = "Name of the state bucket; goes into the backend configuration of the other stacks."
  value       = aws_s3_bucket.state.id
}
