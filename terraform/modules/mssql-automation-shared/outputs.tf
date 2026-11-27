output "ssm_document_name" {
  value = aws_ssm_document.mssql_setup.name
}

output "ssm_document_arn" {
  value = aws_ssm_document.mssql_setup.arn
}

output "ssm_document_version" {
  description = "Latest version of the document (increments when the template or bucket settings change)."
  value       = aws_ssm_document.mssql_setup.latest_version
}

output "instance_policy_arn" {
  description = "Attach to the instance role (in addition to AmazonSSMManagedInstanceCore). Null when create_instance_policy = false."
  value       = one(aws_iam_policy.instance[*].arn)
}

output "instance_policy_json" {
  description = "The instance policy document, for attaching it through your own IAM code."
  value       = data.aws_iam_policy_document.instance.json
}

output "package_s3_url" {
  value = local.package_s3_url
}

output "package_files" {
  description = "S3 keys of the uploaded scripts."
  value       = sort([for o in aws_s3_object.package : o.key])
}

output "artifact_bucket" {
  value = var.artifact_bucket
}

output "instance_config_prefix" {
  value = local.instance_key
}

output "report_s3_uri" {
  value = "s3://${var.artifact_bucket}/${local.report_key}"
}

output "package_version" {
  description = "Changes whenever any automation file changes."
  value       = md5(join("", [for k in sort(keys(aws_s3_object.package)) : aws_s3_object.package[k].source_hash]))
}

output "ssm_output_prefix" {
  description = "S3 key prefix for SSM Run Command output (covered by the instance policy)."
  value       = "${local.report_key}/ssm-output"
}
