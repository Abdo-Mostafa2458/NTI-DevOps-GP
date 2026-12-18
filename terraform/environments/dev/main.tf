data "aws_secretsmanager_secret" "database" {
  name = "nti/dev/database"
}

module "iam" {
  source = "../../modules/iam"

  role_name             = "nti-app-ec2-role"
  instance_profile_name = "nti-app-ec2-profile"
  database_secret_arn   = data.aws_secretsmanager_secret.database.arn
}

module "networking" {
  source = "../../modules/networking"

  name_prefix = "nti"

  vpc_cidr = "10.20.0.0/16"

  availability_zone_a = "eu-north-1a"
  availability_zone_b = "eu-north-1b"

  public_subnet_a_cidr  = "10.20.1.0/24"
  private_subnet_a_cidr = "10.20.2.0/24"

  public_subnet_b_cidr  = "10.20.3.0/24"
  private_subnet_b_cidr = "10.20.4.0/24"
}

module "security" {
  source = "../../modules/security"

  vpc_id = module.networking.vpc_id
}

module "alb" {
  source = "../../modules/alb"

  alb_name          = "nti-alb"
  target_group_name = "nti-app-tg"

  vpc_id = module.networking.vpc_id

  public_subnet_ids = module.networking.public_subnet_ids

  security_group_id = module.security.alb_security_group_id

  certificate_arn = "arn:aws:acm:eu-north-1:155980438968:certificate/ecaf9e61-63a5-4f9c-a61d-a001d204afa5"

  ssl_policy = "ELBSecurityPolicy-TLS13-1-2-Res-PQ-2025-09"
}

module "compute" {
  source = "../../modules/compute"

  launch_template_name = "nti-app-lt"

  ami_id        = "ami-018084e3ec3fb333f"
  instance_type = "t3.micro"

  instance_profile_arn = module.iam.instance_profile_arn

  app_security_group_id = module.security.app_security_group_id

  asg_name = "nti-app-asg"

  min_size         = 2
  desired_capacity = 2
  max_size         = 4

  private_subnet_ids = module.networking.private_subnet_ids

  target_group_arn       = module.alb.target_group_arn
  https_target_group_arn = module.alb.https_target_group_arn

  cpu_target_value = 50
  instance_warmup  = 300
}
