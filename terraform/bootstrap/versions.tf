terraform {
  # 1.10 introduced S3-native state locking (use_lockfile), used by the other stacks.
  required_version = ">= 1.10"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 6.75"
    }
  }

  # This stack creates the bucket that holds everyone else's state, so its own
  # state cannot live there yet. It is kept locally; the stack contains only
  # the bucket, which can be re-imported if the local file is ever lost.
}
