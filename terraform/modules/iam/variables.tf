variable "role_name" {
  description = "Application EC2 IAM role name"
  type        = string
}

variable "instance_profile_name" {
  description = "Application EC2 instance profile name"
  type        = string
}

variable "database_secret_arn" {
  description = "ARN of the application database secret"
  type        = string
}
