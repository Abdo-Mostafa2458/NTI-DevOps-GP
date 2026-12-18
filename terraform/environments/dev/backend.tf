terraform {
  backend "s3" {
    bucket       = "nti-devops-gp-tfstate-155980438968-eu-north-1-20261212"
    key          = "environments/dev/terraform.tfstate"
    region       = "eu-north-1"
    encrypt      = true
    use_lockfile = true
  }
}
