output "host_project_number" {
  description = "Number of the host project, which Parameter needs to address the provider."
  value       = local.host_project.number
}

output "org_ids" {
  description = "Orgs the scanner was granted read access on."
  value       = sort(tolist(local.org_ids))
}

output "provider_name" {
  description = "Full resource name of the workload identity provider Parameter exchanges tokens against."
  value       = google_iam_workload_identity_pool_provider.parameter.name
}

output "scanner_email" {
  description = "Read-only service account Parameter acts as."
  value       = google_service_account.scanner.email
}
