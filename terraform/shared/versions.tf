terraform {
  required_version = ">= 1.10"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 6.75"
    }
  }

  # Partial configuration: bucket, region and (for the emulator) endpoint
  # settings come from a file in ../backend-config, the key from the command
  # line. See the README or the Makefile.
  backend "s3" {}
}
