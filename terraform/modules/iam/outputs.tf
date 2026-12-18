output "app_role_arn" {
  value = aws_iam_role.app.arn
}

output "instance_profile_arn" {
  value = aws_iam_instance_profile.app.arn
}
