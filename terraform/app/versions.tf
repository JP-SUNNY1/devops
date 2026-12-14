terraform {
  required_version = ">= 1.10"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 6.75"
    }
  }

  # Partial configuration: bucket, region and (for the emulator) endpoint
  # settings come from a file in ../backend-config. Each environment gets its
  # own state key (app/staging/..., app/production/...), so staging and
  # production can never overwrite each other's state.
  backend "s3" {}
}
