# One environment's deployment target: an EC2 instance that runs the
# application container, with its firewall, identity and log destination.
#
# The same code serves staging and production; only the values in
# envs/<environment>.tfvars differ.

provider "aws" {
  region = var.aws_region

  # Every resource gets these tags without repeating them. The Project tag
  # is also what limits the CD role to this project's instances.
  default_tags {
    tags = {
      Project     = var.project
      Environment = var.environment
      ManagedBy   = "terraform"
      Stack       = "app"
    }
  }
}

locals {
  name = "${var.project}-${var.environment}"
}

data "aws_caller_identity" "current" {}

# --- Network ---------------------------------------------------------------------

data "aws_vpc" "selected" {
  id      = var.vpc_id
  default = var.vpc_id == null ? true : null
}

data "aws_subnets" "selected" {
  filter {
    name   = "vpc-id"
    values = [data.aws_vpc.selected.id]
  }
}

locals {
  # Sorted so the choice is stable between plans.
  subnet_id = coalesce(var.subnet_id, sort(data.aws_subnets.selected.ids)[0])
}

resource "aws_security_group" "app" {
  name        = "${local.name}-app"
  description = "Application instance: inbound on the app port only"
  vpc_id      = data.aws_vpc.selected.id

  tags = {
    Name = "${local.name}-app"
  }

  # A replacement group is created before the old one is removed, so the
  # instance is never left without a security group.
  lifecycle {
    create_before_destroy = true
  }
}

# The only inbound rule. There is deliberately no port 22: shell access and
# deployments go through AWS Systems Manager, which needs no inbound port.
resource "aws_vpc_security_group_ingress_rule" "app" {
  for_each = toset(var.allowed_ingress_cidrs)

  security_group_id = aws_security_group.app.id
  description       = "Application HTTP from ${each.value}"
  ip_protocol       = "tcp"
  from_port         = var.app_port
  to_port           = var.app_port
  cidr_ipv4         = each.value
}

# Outbound HTTPS only: enough to reach ECR, CloudWatch Logs, Systems Manager
# and the OS package repositories. DNS to the VPC resolver is not filtered by
# security groups.
resource "aws_vpc_security_group_egress_rule" "https" {
  security_group_id = aws_security_group.app.id
  description       = "HTTPS to AWS APIs and package repositories"
  ip_protocol       = "tcp"
  from_port         = 443
  to_port           = 443
  cidr_ipv4         = "0.0.0.0/0"
}

# --- Logs --------------------------------------------------------------------------

# Created here (not by the instance) so the retention period is guaranteed
# and the instance role does not need permission to create log groups.
resource "aws_cloudwatch_log_group" "app" {
  name              = "/${var.project}/${var.environment}/app"
  retention_in_days = var.log_retention_days
}

# --- Container image -----------------------------------------------------------------

data "aws_ecr_repository" "app" {
  name = var.ecr_repository_name
}

# --- Instance identity (no static access keys anywhere) ---------------------------

data "aws_iam_policy_document" "ec2_assume_role" {
  statement {
    actions = ["sts:AssumeRole"]

    principals {
      type        = "Service"
      identifiers = ["ec2.amazonaws.com"]
    }
  }
}

resource "aws_iam_role" "instance" {
  name               = "${local.name}-instance"
  description        = "Role of the ${var.environment} application instance"
  assume_role_policy = data.aws_iam_policy_document.ec2_assume_role.json
}

data "aws_iam_policy_document" "instance" {
  # ECR login tokens are account-wide; the API does not support a resource ARN.
  statement {
    sid       = "EcrLogin"
    actions   = ["ecr:GetAuthorizationToken"]
    resources = ["*"]
  }

  # Pull only, and only from this application's repository.
  statement {
    sid = "PullApplicationImage"
    actions = [
      "ecr:BatchCheckLayerAvailability",
      "ecr:BatchGetImage",
      "ecr:GetDownloadUrlForLayer",
    ]
    resources = [data.aws_ecr_repository.app.arn]
  }

  # Write only, and only to this environment's log group.
  statement {
    sid       = "WriteApplicationLogs"
    actions   = ["logs:CreateLogStream", "logs:PutLogEvents"]
    resources = ["${aws_cloudwatch_log_group.app.arn}:*"]
  }
}

resource "aws_iam_role_policy" "instance" {
  name   = "pull-image-and-write-logs"
  role   = aws_iam_role.instance.id
  policy = data.aws_iam_policy_document.instance.json
}

# AWS-managed policy with exactly what the Systems Manager agent needs to
# register the instance and receive Run Command / Session Manager requests.
resource "aws_iam_role_policy_attachment" "ssm_core" {
  role       = aws_iam_role.instance.name
  policy_arn = "arn:aws:iam::aws:policy/AmazonSSMManagedInstanceCore"
}

resource "aws_iam_instance_profile" "instance" {
  name = "${local.name}-instance"
  role = aws_iam_role.instance.name
}

# --- Instance ------------------------------------------------------------------------

# AWS publishes the id of the current Amazon Linux 2023 AMI as a public
# parameter, so no AMI id is hard-coded per region.
data "aws_ssm_parameter" "al2023_ami" {
  name = "/aws/service/ami-amazon-linux-latest/al2023-ami-kernel-default-x86_64"
}

resource "aws_instance" "app" {
  ami                    = coalesce(var.ami_id, nonsensitive(data.aws_ssm_parameter.al2023_ami.value))
  instance_type          = var.instance_type
  subnet_id              = local.subnet_id
  vpc_security_group_ids = [aws_security_group.app.id]
  iam_instance_profile   = aws_iam_instance_profile.instance.name
  monitoring             = var.enable_detailed_monitoring

  # No key_name: there is no SSH key and no SSH port.

  # The instance bootstraps itself: install Docker, then start the app.
  user_data = templatefile("${path.module}/templates/user_data.sh.tftpl", {
    aws_region           = var.aws_region
    environment          = var.environment
    app_port             = var.app_port
    log_level            = var.log_level
    log_group_name       = aws_cloudwatch_log_group.app.name
    ecr_registry_id      = data.aws_ecr_repository.app.registry_id
    ecr_repository_name  = data.aws_ecr_repository.app.name
    initial_image_tag    = var.initial_image_tag
    bootstrap_script_b64 = filebase64("${path.module}/../../scripts/ec2/bootstrap.sh")
    deploy_script_b64    = filebase64("${path.module}/../../scripts/ec2/deploy.sh")
  })

  # Immutable infrastructure: a change to the bootstrap replaces the
  # instance instead of leaving a half-reconfigured one behind.
  user_data_replace_on_change = true

  metadata_options {
    # IMDSv2 only: metadata requests need a session token, which blocks the
    # classic SSRF route to stealing instance credentials.
    http_tokens = "required"
    # Hop limit 1 keeps the metadata service out of reach of containers on
    # the default bridge network. The Docker daemon (on the host) still
    # reaches it to sign CloudWatch Logs requests.
    http_put_response_hop_limit = 1
    http_endpoint               = "enabled"
  }

  root_block_device {
    volume_type = "gp3"
    volume_size = var.root_volume_size_gb
    encrypted   = true
  }

  tags = {
    Name = "${local.name}-app"
  }

  # The role must be able to pull and log before the bootstrap runs.
  depends_on = [
    aws_iam_role_policy.instance,
    aws_iam_role_policy_attachment.ssm_core,
  ]

  lifecycle {
    # AWS publishes a new AL2023 AMI every few weeks. Without this, every
    # plan after a new release would propose replacing the instance. OS
    # updates are a deliberate change (taint or bump ami_id), not a surprise.
    ignore_changes = [ami]
  }
}
