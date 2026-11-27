variable "region" {
  description = "AWS region of the bucket and of the SQL Server instances."
  type        = string
}

variable "artifact_bucket" {
  description = "Existing S3 bucket that receives the scripts (must already exist)."
  type        = string
  default     = "tvx-mssql-li-setup"
}

variable "artifact_prefix" {
  description = "Key prefix in the bucket. Scripts go to <prefix>/package/, instance configs to <prefix>/instances/, reports to <prefix>/reports/."
  type        = string
  default     = "mssql-automation"
}

variable "name_prefix" {
  description = "Prefix for the SSM document (<prefix>-MssqlReinstall) and the IAM policy (<prefix>-instance)."
  type        = string
  default     = "mssql-automation"
}

variable "create_instance_policy" {
  description = "Also create the IAM policy the SQL Server instance role needs to run the document."
  type        = bool
  default     = true
}

variable "secret_arns" {
  description = "Secrets Manager ARNs of the SQL service account(s) the instances may read. Leave empty if you only use gMSAs."
  type        = list(string)
  default     = []
}

variable "kms_key_arns" {
  description = "Customer-managed KMS keys used by the secrets or the bucket."
  type        = list(string)
  default     = []
}

variable "tags" {
  type = map(string)
  default = {
    Application = "mssql-li-setup"
    ManagedBy   = "terraform"
  }
}
