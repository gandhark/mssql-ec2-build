# One per account/region: uploads the static automation package (scripts/, sql/, config/) to S3, creates the
# SSM Command document that pulls that package from S3 on every invocation, and (optionally) the IAM policy
# SQL Server instances need to run it.

data "aws_region" "current" {}
data "aws_partition" "current" {}

locals {
  source_dir   = coalesce(var.automation_source_dir, "${path.module}/../../..")
  package_key  = "${var.artifact_prefix}/package"
  instance_key = "${var.artifact_prefix}/instances"
  report_key   = "${var.artifact_prefix}/reports"

  package_files = setunion(
    fileset(local.source_dir, "scripts/**"),
    fileset(local.source_dir, "sql/**"),
    fileset(local.source_dir, "config/**"),
  )

  content_types = {
    ps1  = "text/plain"
    psm1 = "text/plain"
    sql  = "text/plain"
    md   = "text/markdown"
    json = "application/json"
  }

  package_s3_url = "https://${var.artifact_bucket}.s3.${data.aws_region.current.name}.amazonaws.com/${local.package_key}/"
  bucket_arn     = "arn:${data.aws_partition.current.partition}:s3:::${var.artifact_bucket}"
}

resource "aws_s3_object" "package" {
  for_each = local.package_files

  bucket       = var.artifact_bucket
  key          = "${local.package_key}/${each.value}"
  source       = "${local.source_dir}/${each.value}"
  source_hash  = filemd5("${local.source_dir}/${each.value}") # re-uploads on change; works with SSE-KMS buckets
  content_type = lookup(local.content_types, reverse(split(".", each.value))[0], "application/octet-stream")
  tags         = var.tags
}

resource "aws_ssm_document" "mssql_setup" {
  name            = "${var.name_prefix}-MssqlReinstall"
  document_type   = "Command"
  document_format = "YAML"
  target_type     = "/AWS::EC2::Instance"
  content = templatefile("${path.module}/ssm-document.yaml.tftpl", {
    package_s3_url  = local.package_s3_url
    bucket          = var.artifact_bucket
    package_prefix  = local.package_key
    instance_prefix = local.instance_key
  })
  tags = var.tags

  # The document's default PackageS3Url points at these objects - upload them first.
  depends_on = [aws_s3_object.package]
}

data "aws_iam_policy_document" "instance" {
  statement {
    sid       = "ReadPackageAndConfig"
    actions   = ["s3:GetObject"]
    resources = ["${local.bucket_arn}/${local.package_key}/*", "${local.bucket_arn}/${local.instance_key}/*"]
  }

  # aws:downloadContent lists the package prefix to download the folder.
  statement {
    sid       = "ListPackage"
    actions   = ["s3:ListBucket"]
    resources = [local.bucket_arn]
    condition {
      test     = "StringLike"
      variable = "s3:prefix"
      values   = ["${local.package_key}/*", local.package_key, "${local.instance_key}/*"]
    }
  }

  statement {
    sid       = "WriteReports"
    actions   = ["s3:PutObject"]
    resources = ["${local.bucket_arn}/${local.report_key}/*"]
  }

  dynamic "statement" {
    for_each = length(var.secret_arns) > 0 ? [1] : []
    content {
      sid       = "ReadServiceAccountSecrets"
      actions   = ["secretsmanager:GetSecretValue", "secretsmanager:DescribeSecret"]
      resources = var.secret_arns
    }
  }

  dynamic "statement" {
    for_each = length(var.kms_key_arns) > 0 ? [1] : []
    content {
      sid       = "DecryptWithCmk"
      actions   = ["kms:Decrypt", "kms:GenerateDataKey"]
      resources = var.kms_key_arns
    }
  }

  # The script tags its own instance with MssqlSetupStatus=<Success|Failed>.
  statement {
    sid       = "TagOwnStatus"
    actions   = ["ec2:CreateTags"]
    resources = ["arn:${data.aws_partition.current.partition}:ec2:*:*:instance/*"]
    condition {
      test     = "StringEquals"
      variable = "aws:ResourceTag/MssqlAutomation"
      values   = ["enabled"]
    }
    condition {
      test     = "ForAllValues:StringEquals"
      variable = "aws:TagKeys"
      values   = ["MssqlSetupStatus"]
    }
  }
}

resource "aws_iam_policy" "instance" {
  count = var.create_instance_policy ? 1 : 0

  name        = "${var.name_prefix}-instance"
  description = "Lets SQL Server EC2 instances run the MssqlAutomation re-install (S3 package, secrets, status tag)."
  policy      = data.aws_iam_policy_document.instance.json
  tags        = var.tags
}
