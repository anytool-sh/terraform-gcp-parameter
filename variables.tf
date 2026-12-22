variable "connection_id" {
  description = "Connection ID shown on the Parameter connect page. It is the only identity the provider accepts."
  type        = string

  validation {
    condition     = can(regex("^g[0-9a-f]{24}$", var.connection_id))
    error_message = "connection_id must be the value from the Parameter connect page (g followed by 24 hex characters)."
  }
}

variable "folder_ids" {
  description = "Folder IDs to grant read access on, for a setup narrower than a whole org."
  type        = list(string)
  default     = []
}

variable "host_project_id" {
  description = "Existing project to hold the workload identity pool and scanner. Leave unset to have the module create a project of Parameter's own, which is recommended."
  type        = string
  default     = null
}

variable "host_project_parent" {
  description = "Parent for the project the module creates, as organizations/<id> or folders/<id>. Defaults to the first org in org_ids or org_domain, or no parent when only projects are connected. Ignored when host_project_id is set."
  type        = string
  default     = null

  validation {
    condition     = var.host_project_parent == null || can(regex("^(organizations|folders)/[0-9]+$", var.host_project_parent))
    error_message = "host_project_parent must look like organizations/123 or folders/123."
  }
}

variable "issuer_url" {
  description = "Parameter's OIDC issuer URL, shown on the connect page."
  type        = string

  validation {
    condition     = startswith(var.issuer_url, "https://")
    error_message = "issuer_url must be an https URL."
  }
}

variable "org_domain" {
  description = "Primary domain of an org to grant access on, looked up instead of typing its numeric ID."
  type        = string
  default     = null
}

variable "org_ids" {
  description = "Numeric IDs of orgs to grant read access on. Orgs that enforce domain restricted sharing must allow the host project's org."
  type        = list(string)
  default     = []
}

variable "project_ids" {
  description = "Project IDs to grant read access on, for a setup without an org or narrower than one."
  type        = list(string)
  default     = []
}

variable "setup_token" {
  description = "Setup token from the Parameter connect page. Needed on the first apply, and again when the orgs change, so apply can tell Parameter about this setup; other runs never use it. Blank counts as unset, since a pipeline passes a removed secret as an empty string. Expires after 7 days."
  type        = string
  default     = null
  sensitive   = true
}

variable "workspace_label" {
  description = "Workspace label shown on the Parameter connect page. It marks the project the module creates as your Parameter workspace's, so a later setup reuses it instead of creating another. Ignored when host_project_id is set."
  type        = string
  default     = null

  validation {
    condition     = var.workspace_label == null || can(regex("^w[0-9a-f]{40}$", var.workspace_label))
    error_message = "workspace_label must be the value from the Parameter connect page (w followed by 40 hex characters)."
  }
}
