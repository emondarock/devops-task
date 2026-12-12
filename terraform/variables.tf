variable "environment" {
  type = string
  validation {
    condition     = contains(["staging", "production"], var.environment)
    error_message = "environment must be staging or production."
  }
}

variable "region" {
  type    = string
  default = "ap-southeast-1"
}

variable "instance_type" {
  type = string
}

variable "log_retention_days" {
  type = number
}

variable "image_tag" {
  description = "Image started on first boot. Later releases are deployed by CI over SSM."
  type        = string
  default     = "0.1.0"
}

variable "github_subject_prefix" {
  description = "OIDC subject prefix from: gh api repos/<owner>/<repo>/actions/oidc/customization/sub"
  type        = string
  default     = "repo:emondarock@48353278/devops-task@1493707003"
}
