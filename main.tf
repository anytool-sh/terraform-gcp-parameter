locals {
  access        = jsondecode(file("${path.module}/scanner-access.json"))
  scanner_roles = toset(local.access.scannerRoles)
  host_apis     = toset(local.access.hostProjectApis)
  pool_id       = "parameter"
  provider_id   = "conn-${var.connection_id}"
  scanner_id    = "parameter-scanner"
  org_ids       = toset(concat(var.org_ids, data.google_organization.by_domain[*].org_id))
  creates_host  = var.host_project_id == null
  host_project  = local.creates_host ? google_project.host[0] : data.google_project.host[0]
  host_labels = merge(
    { parameter-connection = var.connection_id },
    var.workspace_label == null ? {} : {
      parameter-workspace = var.workspace_label
      parameter-scope     = local.parent_is_org ? "organization" : "projects"
    },
  )
  host_parent    = coalesce(var.host_project_parent, try("organizations/${sort(tolist(local.org_ids))[0]}", "none"))
  parent_is_org  = startswith(local.host_parent, "organizations/")
  parent_is_dir  = startswith(local.host_parent, "folders/")
  reports_setup  = trimspace(var.setup_token == null ? "" : var.setup_token) != ""
  pool_principal = "principal://iam.googleapis.com/projects/${local.host_project.number}/locations/global/workloadIdentityPools/${local.pool_id}/subject/${var.connection_id}"
}

data "google_organization" "by_domain" {
  count = var.org_domain == null ? 0 : 1

  domain = var.org_domain
}

data "google_project" "host" {
  count = local.creates_host ? 0 : 1

  project_id = var.host_project_id
}

# Parameter's own project, never one the customer runs, so removing it removes
# Parameter and nothing else. It sits in the first org being connected, since
# domain restricted sharing only accepts a scanner from inside the org, and has
# no parent when only projects are connected. Terraform cannot restore a
# project pending deletion: when Parameter's connect page names an existing
# project, pass it as host_project_id instead of letting this create another.
resource "google_project" "host" {
  count = local.creates_host ? 1 : 0

  project_id      = "parameter-security-${substr(var.connection_id, 1, 10)}"
  name            = "Parameter security"
  org_id          = local.parent_is_org ? trimprefix(local.host_parent, "organizations/") : null
  folder_id       = local.parent_is_dir ? trimprefix(local.host_parent, "folders/") : null
  deletion_policy = "PREVENT"
  labels          = local.host_labels
}

resource "google_project_service" "host" {
  for_each = local.host_apis

  project            = local.host_project.project_id
  service            = each.value
  disable_on_destroy = false
}

# Google takes a while to let the owner of a project created seconds ago use
# its IAM APIs: creating the pool straight away is refused with a 403 that
# clears on its own. Terraform cannot retry a refused create, so wait instead,
# and only for a project this module just made.
resource "time_sleep" "host_ready" {
  count = local.creates_host ? 1 : 0

  create_duration = "60s"

  depends_on = [google_project_service.host]
}

resource "google_iam_workload_identity_pool" "parameter" {
  project                   = local.host_project.project_id
  workload_identity_pool_id = local.pool_id
  display_name              = "Parameter"
  description               = "Lets Parameter read this org without keys."

  depends_on = [google_project_service.host, time_sleep.host_ready]
}

# Pinned to one connection: a token for any other subject is refused before
# it reaches the scanner, so another Parameter customer cannot use this trust.
resource "google_iam_workload_identity_pool_provider" "parameter" {
  project                            = local.host_project.project_id
  workload_identity_pool_id          = google_iam_workload_identity_pool.parameter.workload_identity_pool_id
  workload_identity_pool_provider_id = local.provider_id
  display_name                       = "Parameter connection"
  attribute_condition                = "assertion.sub == '${var.connection_id}'"
  attribute_mapping = {
    "google.subject" = "assertion.sub"
  }

  oidc {
    issuer_uri = var.issuer_url
  }
}

resource "google_service_account" "scanner" {
  project      = local.host_project.project_id
  account_id   = local.scanner_id
  display_name = "Parameter scanner (read-only)"

  # A scanner granted nothing connects but reads nothing, so stop at plan.
  lifecycle {
    precondition {
      condition     = length(local.org_ids) + length(var.folder_ids) + length(var.project_ids) > 0
      error_message = "Nothing to grant. Set org_domain, org_ids, folder_ids or project_ids to what Parameter should read."
    }
  }

  depends_on = [google_project_service.host, time_sleep.host_ready]
}

# One subject, never the whole pool.
resource "google_service_account_iam_member" "scanner_workload_identity_user" {
  service_account_id = google_service_account.scanner.name
  role               = "roles/iam.workloadIdentityUser"
  member             = local.pool_principal

  # The principal names the pool by ID, not by reference, so without this the
  # binding races the pool and is refused because the pool does not exist yet.
  depends_on = [google_iam_workload_identity_pool.parameter]
}

# *_iam_member only: these add Parameter's bindings and never remove anyone
# else's, unlike *_iam_policy or *_iam_binding.
resource "google_organization_iam_member" "scanner" {
  for_each = { for pair in setproduct(local.org_ids, local.scanner_roles) : "${pair[0]}/${pair[1]}" => pair }

  org_id = each.value[0]
  role   = each.value[1]
  member = google_service_account.scanner.member
}

resource "google_folder_iam_member" "scanner" {
  for_each = { for pair in setproduct(toset(var.folder_ids), local.scanner_roles) : "${pair[0]}/${pair[1]}" => pair }

  folder = "folders/${each.value[0]}"
  role   = each.value[1]
  member = google_service_account.scanner.member
}

resource "google_project_iam_member" "scanner" {
  for_each = { for pair in setproduct(toset(var.project_ids), local.scanner_roles) : "${pair[0]}/${pair[1]}" => pair }

  project = each.value[0]
  role    = each.value[1]
  member  = google_service_account.scanner.member
}

# Without the setup token a first apply creates everything but never tells
# Parameter, which then waits on its connect page. Warn instead of failing, so
# later plans, CI runs and removals in the same root never need the token.
check "setup_reported" {
  assert {
    condition     = local.reports_setup
    error_message = "No setup token was set, so this run did not tell Parameter about the setup. On a first apply, or after changing the orgs, set setup_token to the token from the Parameter connect page and apply again. If Parameter already shows this connection, ignore this."
  }
}

# Tells Parameter which host project to trust, so the customer pastes nothing
# back. The token reaches curl through the environment and a file descriptor,
# never its command line, so it stays out of the process list. Parameter keeps
# one org per host project, so a call granting several orgs from one host is
# reported without an org: discovery then reads every project the scanner can
# see, rather than each org overwriting the last.
resource "terraform_data" "report_to_parameter" {
  count = local.reports_setup ? 1 : 0

  triggers_replace = [
    local.host_project.number,
    sort(tolist(local.org_ids)),
    google_iam_workload_identity_pool_provider.parameter.name,
  ]

  provisioner "local-exec" {
    interpreter = ["/bin/bash", "-c"]
    command     = "curl --fail --silent --show-error -X POST \"$PARAMETER_SETUP_URL\" -H @<(printf 'Authorization: Bearer %s\\n' \"$PARAMETER_SETUP_TOKEN\") -H 'Content-Type: application/json' --data \"$PARAMETER_SETUP_BODY\""
    environment = {
      PARAMETER_SETUP_URL   = "${trimsuffix(var.issuer_url, "/")}/setup"
      PARAMETER_SETUP_TOKEN = var.setup_token
      PARAMETER_SETUP_BODY = jsonencode({
        mode = "terraform"
        orgs = length(local.org_ids) == 1 ? [
          for org_id in local.org_ids : {
            gcpOrganizationId = org_id
            hostProjectId     = local.host_project.project_id
            hostProjectNumber = tostring(local.host_project.number)
          }
          ] : [{
            gcpOrganizationId = null
            hostProjectId     = local.host_project.project_id
            hostProjectNumber = tostring(local.host_project.number)
        }]
      })
    }
  }

  depends_on = [
    google_service_account_iam_member.scanner_workload_identity_user,
    google_organization_iam_member.scanner,
    google_folder_iam_member.scanner,
    google_project_iam_member.scanner,
  ]
}
