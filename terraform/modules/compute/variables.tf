variable "launch_template_name" {
  description = "Existing EC2 Launch Template name"
  type        = string
}

variable "ami_id" {
  description = "EC2 AMI ID"
  type        = string
}

variable "instance_type" {
  description = "EC2 instance type"
  type        = string
}

variable "instance_profile_arn" {
  description = "IAM instance profile ARN"
  type        = string
}

variable "app_security_group_id" {
  description = "Application security group ID"
  type        = string
}

variable "asg_name" {
  description = "Auto Scaling Group name"
  type        = string
}

variable "min_size" {
  type = number
}

variable "desired_capacity" {
  type = number
}

variable "max_size" {
  type = number
}

variable "private_subnet_ids" {
  description = "Private subnet IDs"
  type        = list(string)
}

variable "target_group_arn" {
  description = "Application Load Balancer target group ARN"
  type        = string
}

variable "cpu_target_value" {
  description = "Target average CPU utilization percentage"
  type        = number
}

variable "instance_warmup" {
  description = "Instance warmup duration in seconds"
  type        = number
}

variable "https_target_group_arn" {
  description = "Existing HTTPS application target group ARN"
  type        = string
}
