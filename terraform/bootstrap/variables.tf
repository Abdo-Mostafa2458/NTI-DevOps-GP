variable "aws_region" {
  description = "AWS deployment region"
  type        = string
  default     = "eu-north-1"
}

variable "state_bucket_name" {
  description = "Globally unique Terraform state bucket name"
  type        = string
}
