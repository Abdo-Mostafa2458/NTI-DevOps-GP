provider "aws" {
  region = var.aws_region

  default_tags {
    tags = {
      Project   = "NTI-DevOps-GP"
      ManagedBy = "Terraform"
      Purpose   = "Terraform-State"
    }
  }
}
