output "launch_template_id" {
  value = aws_launch_template.app.id
}

output "autoscaling_group_name" {
  value = aws_autoscaling_group.app.name
}

output "autoscaling_group_arn" {
  value = aws_autoscaling_group.app.arn
}

output "cpu_scaling_policy_name" {
  value = aws_autoscaling_policy.cpu_target_tracking.name
}
