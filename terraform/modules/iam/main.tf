data "aws_iam_policy_document" "ec2_assume_role" {
  statement {
    effect  = "Allow"
    actions = ["sts:AssumeRole"]

    principals {
      type        = "Service"
      identifiers = ["ec2.amazonaws.com"]
    }
  }
}

resource "aws_iam_role" "app" {
  name               = var.role_name
  assume_role_policy = data.aws_iam_policy_document.ec2_assume_role.json

  tags = {
    Name        = var.role_name
    Environment = "dev"
    Project     = "nti-devops-gp"
  }
}

resource "aws_iam_instance_profile" "app" {
  name = var.instance_profile_name
  role = aws_iam_role.app.name

  tags = {
    Name = var.instance_profile_name
  }
}

resource "aws_iam_role_policy_attachment" "ssm" {
  role       = aws_iam_role.app.name
  policy_arn = "arn:aws:iam::aws:policy/AmazonSSMManagedInstanceCore"
}

resource "aws_iam_role_policy_attachment" "ecr" {
  role       = aws_iam_role.app.name
  policy_arn = "arn:aws:iam::aws:policy/AmazonEC2ContainerRegistryPullOnly"
}

data "aws_iam_policy_document" "database_secret_read" {
  statement {
    sid    = "ReadApplicationDatabaseSecret"
    effect = "Allow"

    actions = [
      "secretsmanager:GetSecretValue",
      "secretsmanager:DescribeSecret"
    ]

    resources = [var.database_secret_arn]
  }
}

resource "aws_iam_role_policy" "database_secret_read" {
  name   = "${var.role_name}-database-secret-read"
  role   = aws_iam_role.app.name
  policy = data.aws_iam_policy_document.database_secret_read.json
}
