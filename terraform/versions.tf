terraform {
  required_version = ">= 1.10" # first version with S3 native state locking
  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 6.0"
    }
  }

  # bucket, key and region come from envs/<env>.s3.tfbackend
  backend "s3" {
    encrypt      = true
    use_lockfile = true
  }
}

provider "aws" {
  region = var.region
  default_tags {
    tags = { Project = "devops-task", Environment = var.environment, ManagedBy = "terraform" }
  }
}
