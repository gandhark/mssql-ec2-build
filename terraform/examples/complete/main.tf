# Example: one SQL Server EC2 instance from the AWS License Included AMI, re-installed onto D:/E:/I:/F:
# by MssqlAutomation after the domain join. Adapt the instance part to your existing code; the domain
# join stays in your existing automation.

terraform {
  required_version = ">= 1.5.0"
  required_providers {
    aws = { source = "hashicorp/aws", version = ">= 5.30" }
  }
}

provider "aws" {
  region = var.region
}

# ---- Shared pieces, deployed once by terraform/ssm-document ------------------------------------
# That stack uploads the scripts to s3://<artifact_bucket>/<artifact_prefix>/package/ and creates the
# SSM document + instance IAM policy. Here we only look them up, so nothing is created twice.
data "aws_ssm_document" "mssql_setup" {
  name = "${var.automation_name_prefix}-MssqlReinstall"
}

data "aws_iam_policy" "mssql_instance" {
  name = "${var.automation_name_prefix}-instance"
}

data "aws_region" "current" {}

locals {
  automation = {
    ssm_document_name      = data.aws_ssm_document.mssql_setup.name
    instance_policy_arn    = data.aws_iam_policy.mssql_instance.arn
    package_s3_url         = "https://${var.artifact_bucket}.s3.${data.aws_region.current.name}.amazonaws.com/${var.artifact_prefix}/package/"
    instance_config_prefix = "${var.artifact_prefix}/instances"
    report_s3_uri          = "s3://${var.artifact_bucket}/${var.artifact_prefix}/reports"
    ssm_output_prefix      = "${var.artifact_prefix}/reports/ssm-output"
  }
}

# ---- Instance --------------------------------------------------------------------------------
locals {
  # nonprod runs SQL Server 2022 Web, prod runs SQL Server 2022 Standard (both License Included).
  sql_edition = var.environment == "prod" ? "Standard" : "Web"
  ami_filter  = coalesce(var.ami_name_filter, "Windows_Server-${var.windows_version}-English-Full-SQL_2022_${local.sql_edition}-*")
}

data "aws_ami" "sql_li" {
  most_recent = true
  owners      = ["amazon"]
  filter {
    name   = "name"
    values = [local.ami_filter]
  }
}

resource "aws_instance" "sql" {
  ami                    = data.aws_ami.sql_li.id
  instance_type          = var.instance_type
  subnet_id              = var.subnet_id
  vpc_security_group_ids = var.security_group_ids
  iam_instance_profile   = var.instance_profile_name

  metadata_options {
    http_tokens = "required" # IMDSv2 - the script uses it
  }

  root_block_device {
    volume_size = 100
    volume_type = "gp3"
    encrypted   = true
  }

  tags = merge(var.tags, {
    Name            = var.instance_name
    MssqlAutomation = "enabled" # lets the instance write its MssqlSetupStatus tag
  })

  lifecycle {
    ignore_changes = [ami, tags["MssqlSetupStatus"]]
  }
}

# ---- Your existing domain-join automation goes here -------------------------------------------
# e.g. module "domain_join" { ... }  or  resource "aws_ssm_association" "domain_join" { ... }
# The SQL module below must depend on it (see depends_on). The script also waits for the domain
# join itself (secure channel healthy, no pending reboot), so a race is harmless.

module "mssql_instance" {
  source = "../../modules/mssql-instance"

  instance_id        = aws_instance.sql.id
  instance_role_name = var.instance_role_name

  ssm_document_name      = local.automation.ssm_document_name
  instance_policy_arn    = local.automation.instance_policy_arn
  package_s3_url         = local.automation.package_s3_url
  artifact_bucket        = var.artifact_bucket
  instance_config_prefix = local.automation.instance_config_prefix
  report_s3_uri          = local.automation.report_s3_uri
  ssm_output_prefix      = local.automation.ssm_output_prefix

  sql_edition                = local.sql_edition
  service_account_secret_arn = var.sql_service_secret_arn
  sysadmin_accounts          = var.sysadmin_accounts

  # Sizes must differ from each other (used as a fallback to identify the disks).
  volumes = {
    D = { size = 100, device_name = "xvdd", label = "SQL_BIN" }    # binaries
    E = { size = 300, device_name = "xvde", label = "SQL_DATA" }   # system + user data, tempdb data
    I = { size = 150, device_name = "xvdi", label = "SQL_LOG" }    # transaction logs, tempdb log
    F = { size = 500, device_name = "xvdf", label = "SQL_BACKUP" } # full / diff / log backups
  }

  sql_config_overrides = {
    Backup = {
      FullFrequency      = "Weekly"
      FullDayOfWeek      = "Sunday"
      LogIntervalMinutes = 15
      RetentionDaysFull  = 14
    }
  }

  # Uncomment to make `terraform apply` wait until SQL Server is re-installed and validated.
  # wait_for_success_timeout_seconds = 7200

  tags = var.tags

  depends_on = [aws_instance.sql /* , module.domain_join */]
}

output "instance_id" { value = aws_instance.sql.id }
output "sql_volumes" { value = module.mssql_instance.volume_ids }
output "setup_report" { value = module.mssql_instance.report_s3_uri }
