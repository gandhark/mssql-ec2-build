variable "name_prefix" {
  description = "Prefix for the SSM document and IAM policy names."
  type        = string
  default     = "mssql-automation"
}

variable "artifact_bucket" {
  description = "Existing S3 bucket that holds the automation package, per-instance configs and run reports."
  type        = string
}

variable "artifact_prefix" {
  description = "Key prefix inside the bucket (no leading/trailing slash)."
  type        = string
  default     = "mssql-automation"
  validation {
    condition     = can(regex("^[A-Za-z0-9_.-]+(/[A-Za-z0-9_.-]+)*$", var.artifact_prefix))
    error_message = "artifact_prefix must not start or end with '/' and may only contain letters, digits, '_', '.', '-' and '/'."
  }
}

variable "automation_source_dir" {
  description = "Path to the repository root containing scripts/, sql/ and config/ (default: this repository)."
  type        = string
  default     = null
}

variable "create_instance_policy" {
  description = "Create the IAM policy that SQL Server instance roles need (attach it with the mssql-instance module or yourself)."
  type        = bool
  default     = true
}

variable "secret_arns" {
  description = "Secrets Manager ARNs the instances may read (SQL / Agent service account, optional sa password). Empty = no secret access (gMSA only)."
  type        = list(string)
  default     = []
}

variable "kms_key_arns" {
  description = "Customer-managed KMS keys used by the secrets and/or the bucket (leave empty for AWS managed keys)."
  type        = list(string)
  default     = []
}

variable "tags" {
  type    = map(string)
  default = {}
}
