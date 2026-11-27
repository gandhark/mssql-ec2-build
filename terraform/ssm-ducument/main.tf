# Deploys the SQL Server re-install automation as an SSM document:
#   1. uploads the static scripts (scripts/, sql/, config/ of this repository) to the existing bucket
#      s3://tvx-mssql-li-setup/mssql-automation/package/
#   2. creates the SSM Command document <name_prefix>-MssqlReinstall, which downloads that package from S3
#      on every invocation and runs scripts/Invoke-MssqlSetup.ps1 on the instance
#   3. optionally creates the IAM policy that the SQL Server instance role needs
#
# Re-running `terraform apply` after changing any script re-uploads only the changed files; the next
# document invocation picks them up - the document itself does not need a new version.

# Fails the plan early if the bucket does not exist or is not reachable.
data "aws_s3_bucket" "artifacts" {
  bucket = var.artifact_bucket
}

module "mssql_automation" {
  source = "../modules/mssql-automation-shared"

  artifact_bucket        = data.aws_s3_bucket.artifacts.id
  artifact_prefix        = var.artifact_prefix
  name_prefix            = var.name_prefix
  automation_source_dir  = "${path.module}/../.."
  create_instance_policy = var.create_instance_policy
  secret_arns            = var.secret_arns
  kms_key_arns           = var.kms_key_arns
}
