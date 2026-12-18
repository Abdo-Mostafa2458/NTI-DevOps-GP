resource "aws_lb" "this" {
  name               = var.alb_name
  internal           = false
  load_balancer_type = "application"

  security_groups = [var.security_group_id]
  subnets         = var.public_subnet_ids
  ip_address_type = "ipv4"

  enable_deletion_protection       = false
  enable_cross_zone_load_balancing = true
  enable_http2                     = true

  idle_timeout                                = 60
  client_keep_alive                           = 3600
  desync_mitigation_mode                      = "defensive"
  drop_invalid_header_fields                  = false
  preserve_host_header                        = false
  xff_header_processing_mode                  = "append"
  enable_xff_client_port                      = false
  enable_tls_version_and_cipher_suite_headers = false
  enable_waf_fail_open                        = false
  enable_zonal_shift                          = false

  tags = {}

  lifecycle {
    prevent_destroy = true
  }
}

resource "aws_lb_target_group" "app" {
  name        = var.target_group_name
  port        = 80
  protocol    = "HTTP"
  target_type = "instance"
  vpc_id      = var.vpc_id

  protocol_version = "HTTP1"

  deregistration_delay = 300
  slow_start           = 0

  load_balancing_algorithm_type     = "round_robin"
  load_balancing_cross_zone_enabled = "use_load_balancer_configuration"
  load_balancing_anomaly_mitigation = "off"

  health_check {
    enabled             = true
    protocol            = "HTTP"
    port                = "traffic-port"
    path                = "/"
    matcher             = "200"
    interval            = 30
    timeout             = 5
    healthy_threshold   = 5
    unhealthy_threshold = 2
  }

  stickiness {
    enabled         = false
    type            = "lb_cookie"
    cookie_duration = 86400
  }

  lifecycle {
    prevent_destroy = true
  }
}


# Existing HTTPS backend Target Group.
resource "aws_lb_target_group" "app_https" {
  name        = "nti-app-tg-https"
  port        = 443
  protocol    = "HTTPS"
  target_type = "instance"
  vpc_id      = var.vpc_id

  protocol_version     = "HTTP1"
  deregistration_delay = 300

  health_check {
    enabled             = true
    protocol            = "HTTPS"
    port                = "traffic-port"
    path                = "/healthz"
    matcher             = "200"
    interval            = 15
    timeout             = 5
    healthy_threshold   = 2
    unhealthy_threshold = 3
  }

  tags = {
    Environment = "dev"
    Name        = "nti-app-tg-https"
    Project     = "NTI-DevOps-GP"
  }

  lifecycle {
    prevent_destroy = true
  }
}

# HTTP Listener: Redirect to HTTPS

resource "aws_lb_listener" "http" {
  load_balancer_arn = aws_lb.this.arn
  port              = 80
  protocol          = "HTTP"

  default_action {
    type = "redirect"

    redirect {
      port        = "443"
      protocol    = "HTTPS"
      host        = "#{host}"
      path        = "/#{path}"
      query       = "#{query}"
      status_code = "HTTP_301"
    }
  }

  lifecycle {
    prevent_destroy = true
  }
}

# HTTPS Listener: Forward to Application Target Group

resource "aws_lb_listener" "https" {
  load_balancer_arn = aws_lb.this.arn
  port              = 443
  protocol          = "HTTPS"

  ssl_policy      = var.ssl_policy
  certificate_arn = var.certificate_arn

  default_action {
    type             = "forward"
    target_group_arn = aws_lb_target_group.app_https.arn

    forward {
      target_group {
        arn    = aws_lb_target_group.app_https.arn
        weight = 1
      }

      stickiness {
        enabled  = false
        duration = 3600
      }
    }
  }

  lifecycle {
    prevent_destroy = true
  }
}
