variable "aws_region" {
  description = "AWS deployment region"
  type        = string
  default     = "eu-north-1"
}

variable "project_name" {
  description = "Project name"
  type        = string
  default     = "nti-devops-gp"
}

variable "environment" {
  description = "Deployment environment"
  type        = string
  default     = "dev"
}
