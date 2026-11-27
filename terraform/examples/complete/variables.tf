variable "region" { type = string }
variable "artifact_bucket" { type = string }
variable "instance_name" { type = string }
variable "instance_type" {
  type    = string
  default = "r6i.xlarge"
}
variable "environment" {
  description = "nonprod -> SQL Server 2022 Web, prod -> SQL Server 2022 Standard (AMI and edition check)."
  type        = string
  validation {
    condition     = contains(["nonprod", "prod"], var.environment)
    error_message = "environment must be \"nonprod\" or \"prod\"."
  }
}
variable "windows_version" {
  description = "Windows Server version in the AWS License Included AMI name."
  type        = string
  default     = "2019"
}
variable "ami_name_filter" {
  description = "Override the AMI name pattern (default: Windows_Server-<windows_version>-English-Full-SQL_2022_<Web|Standard>-*)."
  type        = string
  default     = null
}
variable "subnet_id" { type = string }
variable "security_group_ids" { type = list(string) }
variable "instance_profile_name" { type = string }
variable "instance_role_name" { type = string }
variable "sql_service_secret_arn" { type = string }
variable "sysadmin_accounts" { type = list(string) }
variable "tags" {
  type    = map(string)
  default = {}
}
variable "artifact_prefix" {
  description = "Same artifact_prefix as used by terraform/ssm-document."
  type        = string
  default     = "mssql-automation"
}
variable "automation_name_prefix" {
  description = "Same name_prefix as used by terraform/ssm-document (document <prefix>-MssqlReinstall, policy <prefix>-instance)."
  type        = string
  default     = "mssql-automation"
}
