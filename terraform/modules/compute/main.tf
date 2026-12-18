resource "aws_launch_template" "app" {
  name          = var.launch_template_name
  image_id      = var.ami_id
  instance_type = var.instance_type

  iam_instance_profile {
    arn = var.instance_profile_arn
  }

  vpc_security_group_ids = [
    var.app_security_group_id
  ]

  user_data = base64gzip(file("${path.module}/user_data.sh"))

  metadata_options {
    http_endpoint               = "enabled"
    http_tokens                 = "required"
    http_put_response_hop_limit = 2
  }

  update_default_version = true

  lifecycle {
    prevent_destroy = true
  }
}

resource "aws_autoscaling_group" "app" {
  name = var.asg_name

  min_size         = var.min_size
  desired_capacity = var.desired_capacity
  max_size         = var.max_size

  vpc_zone_identifier = var.private_subnet_ids

  target_group_arns = [
    var.target_group_arn,
    var.https_target_group_arn
  ]

  health_check_type         = "ELB"
  health_check_grace_period = 300
  default_cooldown          = 300

  termination_policies = ["Default"]

  availability_zone_distribution {
    capacity_distribution_strategy = "balanced-best-effort"
  }

  capacity_reservation_specification {
    capacity_reservation_preference = "default"
  }

  launch_template {
    id      = aws_launch_template.app.id
    version = "$Default"
  }

  lifecycle {
    prevent_destroy = true

    # Allow Auto Scaling to manage desired capacity.
    ignore_changes = [
      desired_capacity
    ]
  }
}

resource "aws_autoscaling_policy" "cpu_target_tracking" {
  name                      = "${var.asg_name}-cpu-target-tracking"
  autoscaling_group_name    = aws_autoscaling_group.app.name
  policy_type               = "TargetTrackingScaling"
  estimated_instance_warmup = var.instance_warmup


  target_tracking_configuration {
    predefined_metric_specification {
      predefined_metric_type = "ASGAverageCPUUtilization"
    }

    target_value     = var.cpu_target_value
    disable_scale_in = false
  }
}
