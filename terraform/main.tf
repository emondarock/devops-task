data "aws_caller_identity" "current" {}

data "aws_vpc" "default" {
  default = true
}

data "aws_subnets" "default" {
  filter {
    name   = "vpc-id"
    values = [data.aws_vpc.default.id]
  }
  filter {
    name   = "default-for-az"
    values = ["true"]
  }
}

data "aws_ssm_parameter" "al2023" {
  name = "/aws/service/ami-amazon-linux-latest/al2023-ami-kernel-default-x86_64"
}

locals {
  name       = "devops-task-${var.environment}"
  account_id = data.aws_caller_identity.current.account_id
  # Created by terraform/bootstrap.
  ecr_arn  = "arn:aws:ecr:${var.region}:${local.account_id}:repository/devops-task"
  ecr_url  = "${local.account_id}.dkr.ecr.${var.region}.amazonaws.com/devops-task"
  oidc_arn = "arn:aws:iam::${local.account_id}:oidc-provider/token.actions.githubusercontent.com"
}

resource "aws_cloudwatch_log_group" "app" {
  name              = "/devops-task/${var.environment}"
  retention_in_days = var.log_retention_days
}

# HTTP in, HTTPS out. No SSH: access and deploys go through SSM.
resource "aws_security_group" "app" {
  name        = local.name
  description = "HTTP in, HTTPS out"
  vpc_id      = data.aws_vpc.default.id
}

resource "aws_vpc_security_group_ingress_rule" "http" {
  security_group_id = aws_security_group.app.id
  cidr_ipv4         = "0.0.0.0/0"
  ip_protocol       = "tcp"
  from_port         = 80
  to_port           = 80
}

resource "aws_vpc_security_group_egress_rule" "https" {
  security_group_id = aws_security_group.app.id
  cidr_ipv4         = "0.0.0.0/0"
  ip_protocol       = "tcp"
  from_port         = 443
  to_port           = 443
}

resource "aws_instance" "app" {
  ami                         = data.aws_ssm_parameter.al2023.value
  instance_type               = var.instance_type
  subnet_id                   = sort(data.aws_subnets.default.ids)[0]
  vpc_security_group_ids      = [aws_security_group.app.id]
  iam_instance_profile        = aws_iam_instance_profile.app.name
  associate_public_ip_address = true
  user_data_replace_on_change = true

  user_data = templatefile("${path.module}/user_data.sh.tftpl", {
    region      = var.region
    repository  = local.ecr_url
    log_group   = aws_cloudwatch_log_group.app.name
    environment = var.environment
    image_tag   = var.image_tag
    deploy_sh   = base64encode(replace(file("${path.module}/../scripts/deploy.sh"), "\r\n", "\n"))
  })

  # IMDSv2 only; hop limit 1 keeps containers away from the instance credentials.
  metadata_options {
    http_tokens                 = "required"
    http_put_response_hop_limit = 1
  }

  root_block_device {
    volume_type = "gp3"
    encrypted   = true
  }

  lifecycle {
    ignore_changes = [ami] # a new AMI release must not replace a running server
  }

  tags = { Name = local.name }

  depends_on = [aws_iam_role_policy.instance, aws_iam_role_policy_attachment.ssm]
}
