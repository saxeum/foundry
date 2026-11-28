variable "aws_region" {
  description = "AWS region for the ECR repositories."
  type        = string
  default     = "ap-southeast-2"
}

variable "project" {
  description = "Platform prefix for names and tags."
  type        = string
  default     = "foundry"
}

variable "github_owner" {
  description = "GitHub owner in the OIDC subject. The app repos live under it."
  type        = string
  default     = "saxeum"
}

variable "github_owner_id" {
  description = "Immutable GitHub org id used in the subject. GitHub presents repo:owner@id/repo@id:ref:..., and other repositories in this organisation already trust that form."
  type        = string
  default     = "343752441"
}

variable "apps" {
  description = "Apps with image repositories. Adding an app is a platform PR: one entry here, then the onboarding steps."
  type        = list(string)
  default     = ["app1"]
}

variable "argo_repo" {
  description = "Repository that resolves registry commits to image digests. Its main branch may describe images here and nothing else."
  type        = string
  default     = "foundry-argo"
}
