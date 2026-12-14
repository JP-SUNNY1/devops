# Creates the S3 bucket that stores Terraform state for the other stacks.
# Run once per AWS account, before anything else.

provider "aws" {
  region            = var.aws_region
  s3_use_path_style = var.emulator

  default_tags {
    tags = {
      Project   = "devops-task"
      ManagedBy = "terraform"
      Stack     = "bootstrap"
    }
  }
}

resource "aws_s3_bucket" "state" {
  bucket = var.state_bucket_name

  # State is the only record of what Terraform manages; never delete it by
  # accident. Remove this block deliberately if the bucket must go.
  lifecycle {
    prevent_destroy = true
  }
}

# Every state write becomes a new object version, so a bad apply or a
# corrupted state file can be rolled back.
resource "aws_s3_bucket_versioning" "state" {
  bucket = aws_s3_bucket.state.id

  versioning_configuration {
    status = "Enabled"
  }
}

# State files contain resource attributes and sometimes secrets: encrypt at rest.
resource "aws_s3_bucket_server_side_encryption_configuration" "state" {
  bucket = aws_s3_bucket.state.id

  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm = "AES256"
    }
  }
}

# Belt and braces: the bucket can never be made public, whatever ACL or
# policy someone attaches later.
resource "aws_s3_bucket_public_access_block" "state" {
  bucket = aws_s3_bucket.state.id

  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

# Old state versions are useful for recovery but not forever.
resource "aws_s3_bucket_lifecycle_configuration" "state" {
  bucket = aws_s3_bucket.state.id

  rule {
    id     = "expire-old-state-versions"
    status = "Enabled"

    filter {}

    noncurrent_version_expiration {
      noncurrent_days = 90
    }

    abort_incomplete_multipart_upload {
      days_after_initiation = 7
    }
  }

  depends_on = [aws_s3_bucket_versioning.state]
}
