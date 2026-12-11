# Amazon Redshift Serverless — analytics warehouse (Terraform)
#
# Provisions: S3 bucket (staging data), a KMS key, the IAM role Redshift
# uses to read S3, a VPC with private subnets in two AZs, and a Redshift
# Serverless namespace + workgroup (base capacity 32 RPU).
#
# Cost warning: a serverless workgroup bills per RPU-hour only while
# queries run, and nothing when idle — but the habit that keeps the bill
# at zero is `terraform destroy` when you are done experimenting.
#
# Usage:
#   terraform init
#   terraform apply
#   aws s3 cp data/orders.parquet s3://<bucket>/raw/orders/
#   psql "host=<workgroup-endpoint> port=5439 dbname=analytics user=admin" \
#     -c "COPY staging.orders FROM 's3://<bucket>/raw/orders/' \
#         IAM_ROLE '<redshift-role-arn>' FORMAT AS PARQUET;"

terraform {
  required_version = ">= 1.9"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 5.0"
    }
    random = {
      source  = "hashicorp/random"
      version = "~> 3.0"
    }
  }
}

provider "aws" {
  region = var.aws_region
}

# ---------------------------------------------------------------------------
# Variables
# ---------------------------------------------------------------------------

variable "aws_region" {
  description = "AWS region for the Redshift resources."
  type        = string
  default     = "ap-southeast-1" # Singapore — closest to Indonesia
}

variable "project" {
  description = "Name prefix for every resource."
  type        = string
  default     = "redshift-analytics"
}

variable "base_capacity" {
  description = "Serverless base capacity in RPU (8–512, increments of 8). 32 RPU is a sensible demo size; raise it if the first queries feel slow."
  type        = number
  default     = 32
}

variable "admin_username" {
  description = "Master username for the Redshift database."
  type        = string
  default     = "admin"
}

# ---------------------------------------------------------------------------
# S3 — staging bucket for data to load (COPY source, Spectrum location)
# ---------------------------------------------------------------------------

resource "random_id" "bucket_suffix" {
  byte_length = 4
}

resource "aws_s3_bucket" "staging" {
  bucket        = "${var.project}-staging-${random_id.bucket_suffix.hex}"
  force_destroy = true # demo only: lets `terraform destroy` empty the bucket

  tags = {
    Name        = "${var.project}-staging"
    Project     = var.project
    Environment = "demo"
  }
}

resource "aws_s3_bucket_versioning" "staging" {
  bucket = aws_s3_bucket.staging.id

  versioning_configuration {
    status = "Enabled" # staged files you can roll back to
  }
}

resource "aws_s3_bucket_server_side_encryption_configuration" "staging" {
  bucket = aws_s3_bucket.staging.id

  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm = "AES256"
    }
  }
}

resource "aws_s3_bucket_public_access_block" "staging" {
  bucket                  = aws_s3_bucket.staging.id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

# ---------------------------------------------------------------------------
# KMS — customer-managed key for the warehouse (at-rest encryption)
# ---------------------------------------------------------------------------

resource "aws_kms_key" "redshift" {
  description             = "Encryption key for the ${var.project} warehouse."
  deletion_window_in_days = 7
  enable_key_rotation     = true

  tags = {
    Name    = "${var.project}-kms"
    Project = var.project
  }
}

# ---------------------------------------------------------------------------
# IAM — role Redshift assumes to read S3 (COPY, Spectrum, UNLOAD)
# ---------------------------------------------------------------------------

data "aws_iam_policy_document" "redshift_assume_role" {
  statement {
    effect  = "Allow"
    actions = ["sts:AssumeRole"]

    principals {
      type        = "Service"
      identifiers = ["redshift.amazonaws.com"]
    }
  }
}

resource "aws_iam_role" "redshift" {
  name               = "${var.project}-role"
  assume_role_policy = data.aws_iam_policy_document.redshift_assume_role.json

  tags = {
    Project = var.project
  }
}

# Narrow S3 access to our own staging bucket (least privilege: the role can
# read and write objects here, and nothing anywhere else).
resource "aws_iam_role_policy" "redshift_s3" {
  name = "${var.project}-s3-access"
  role = aws_iam_role.redshift.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect = "Allow"
        Action = [
          "s3:GetObject",
          "s3:PutObject",
          "s3:ListBucket",
        ]
        Resource = [
          aws_s3_bucket.staging.arn,
          "${aws_s3_bucket.staging.arn}/*",
        ]
      },
    ]
  })
}

# ---------------------------------------------------------------------------
# Networking — VPC so the warehouse stays private
# ---------------------------------------------------------------------------

resource "aws_vpc" "analytics" {
  cidr_block           = "10.0.0.0/16"
  enable_dns_hostnames = true
  enable_dns_support   = true

  tags = {
    Name    = "${var.project}-vpc"
    Project = var.project
  }
}

data "aws_availability_zones" "available" {
  state = "available"
}

resource "aws_subnet" "private" {
  count = 2

  vpc_id            = aws_vpc.analytics.id
  cidr_block        = cidrsubnet(aws_vpc.analytics.cidr_block, 8, count.index + 1)
  availability_zone = data.aws_availability_zones.available.names[count.index]

  tags = {
    Name    = "${var.project}-private-${count.index + 1}"
    Project = var.project
  }
}

# Private S3 access: COPY and Spectrum read data without touching the internet.
resource "aws_vpc_endpoint" "s3" {
  vpc_id            = aws_vpc.analytics.id
  service_name      = "com.amazonaws.${var.aws_region}.s3"
  vpc_endpoint_type = "Gateway"
  route_table_ids   = [aws_vpc.analytics.main_route_table_id]

  tags = {
    Name    = "${var.project}-s3-endpoint"
    Project = var.project
  }
}

# Redshift listens on 5439; only clients inside the VPC may reach it.
resource "aws_security_group" "redshift" {
  name        = "${var.project}-sg"
  description = "Allow Redshift traffic (5439) from inside the VPC only."
  vpc_id      = aws_vpc.analytics.id

  ingress {
    description = "SQL clients inside the VPC"
    from_port   = 5439
    to_port     = 5439
    protocol    = "tcp"
    cidr_blocks = [aws_vpc.analytics.cidr_block]
  }

  egress {
    description = "Outbound (S3 via VPC endpoint, KMS, CloudWatch)"
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }

  tags = {
    Name    = "${var.project}-sg"
    Project = var.project
  }
}

resource "aws_redshift_subnet_group" "analytics" {
  name        = "${var.project}-subnets"
  description = "Private subnets for the Redshift Serverless workgroup."
  subnet_ids  = aws_subnet.private[*].id

  tags = {
    Project = var.project
  }
}

# ---------------------------------------------------------------------------
# Admin credentials — generated, stored in Secrets Manager, never in code
# ---------------------------------------------------------------------------

resource "random_password" "admin" {
  length           = 20
  special          = false # Redshift rejects some special characters
  min_upper        = 1
  min_lower        = 1
  min_numeric      = 1
  override_special = "!#$%&*()-_=+[]{}?"
}

resource "aws_secretsmanager_secret" "admin" {
  name        = "${var.project}-admin"
  description = "Redshift admin credentials for ${var.project}."

  tags = {
    Project = var.project
  }
}

resource "aws_secretsmanager_secret_version" "admin" {
  secret_id = aws_secretsmanager_secret.admin.id

  secret_string = jsonencode({
    username = var.admin_username
    password = random_password.admin.result
  })
}

# ---------------------------------------------------------------------------
# Redshift Serverless — namespace (databases) + workgroup (compute)
# ---------------------------------------------------------------------------

resource "aws_redshiftserverless_namespace" "analytics" {
  namespace_name      = "${var.project}-ns"
  db_name             = "analytics"
  admin_username      = var.admin_username
  admin_user_password = random_password.admin.result
  kms_key_id          = aws_kms_key.redshift.arn
  default_iam_role_arn = aws_iam_role.redshift.arn

  # Audit logs: user logins, connections, and every query run.
  log_exports = ["userlog", "connectionlog", "useractivitylog"]

  tags = {
    Project = var.project
  }
}

resource "aws_redshiftserverless_workgroup" "analytics" {
  workgroup_name       = "${var.project}-wg"
  namespace_name       = aws_redshiftserverless_namespace.analytics.namespace_name
  base_capacity        = var.base_capacity
  subnet_ids           = aws_subnet.private[*].id
  security_group_ids   = [aws_security_group.redshift.id]
  publicly_accessible  = false # private subnets only — reach it via VPN, bastion, or VPC peering
  enhanced_vpc_routing = true  # all traffic (S3, KMS, CloudWatch) stays inside the VPC

  config_parameter {
    parameter_key   = "enable_user_activity_logging"
    parameter_value = "true"
  }

  config_parameter {
    parameter_key   = "max_query_execution_time"
    parameter_value = "3600" # kill runaway queries after one hour
  }

  tags = {
    Project = var.project
  }
}

# ---------------------------------------------------------------------------
# Outputs
# ---------------------------------------------------------------------------

output "s3_staging_bucket" {
  description = "Bucket for staging data (COPY source, Spectrum location)."
  value       = aws_s3_bucket.staging.bucket
}

output "workgroup_endpoint" {
  description = "JDBC/ODBC endpoint of the Redshift Serverless workgroup (host:port)."
  value       = "${aws_redshiftserverless_workgroup.analytics.endpoint[0].address}:${aws_redshiftserverless_workgroup.analytics.endpoint[0].port}"
}

output "redshift_role_arn" {
  description = "IAM role ARN to pass to COPY / Spectrum / UNLOAD statements."
  value       = aws_iam_role.redshift.arn
}

output "admin_secret_arn" {
  description = "Secrets Manager ARN holding the admin username and password."
  value       = aws_secretsmanager_secret.admin.arn
}
