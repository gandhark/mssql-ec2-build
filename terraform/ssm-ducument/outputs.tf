output "ssm_document_name" {
  value = module.mssql_automation.ssm_document_name
}

output "ssm_document_arn" {
  value = module.mssql_automation.ssm_document_arn
}

output "package_s3_url" {
  description = "Folder the document downloads the scripts from."
  value       = module.mssql_automation.package_s3_url
}

output "uploaded_files" {
  value = module.mssql_automation.package_files
}

output "instance_config_location" {
  description = "Each instance needs its config here (written by the mssql-instance module)."
  value       = "s3://${var.artifact_bucket}/${module.mssql_automation.instance_config_prefix}/<instance-id>.json"
}

output "instance_policy_arn" {
  description = "Attach to the SQL Server instance role, next to AmazonSSMManagedInstanceCore."
  value       = module.mssql_automation.instance_policy_arn
}

output "run_example" {
  description = "Run the document on an instance by hand (the config is located from the instance id)."
  value = join(" ", [
    "aws ssm send-command --region ${var.region}",
    "--document-name ${module.mssql_automation.ssm_document_name}",
    "--instance-ids <instance-id>",
    "--output-s3-bucket-name ${var.artifact_bucket}",
    "--output-s3-key-prefix ${module.mssql_automation.ssm_output_prefix}/<instance-id>",
  ])
}
