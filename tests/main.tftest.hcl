mock_provider "google" {
  override_data {
    target = data.google_project.host
    values = {
      project_id = "acme-parameter"
      number     = "111111111111"
    }
  }
  override_data {
    target = data.google_organization.by_domain
    values = {
      org_id = "333"
    }
  }
}

variables {
  connection_id   = "g0123456789abcdef01234567"
  issuer_url      = "https://app.parameter.ai/api/gcp-identity"
  host_project_id = "acme-parameter"
  org_ids         = ["111", "222"]
  setup_token     = "v1.payload.signature"
}

run "pins_the_provider_to_one_connection" {
  command = plan

  assert {
    condition     = google_iam_workload_identity_pool_provider.parameter.attribute_condition == "assertion.sub == 'g0123456789abcdef01234567'"
    error_message = "The provider must accept only this connection's subject."
  }

  assert {
    condition     = google_service_account_iam_member.scanner_workload_identity_user.member == "principal://iam.googleapis.com/projects/111111111111/locations/global/workloadIdentityPools/parameter/subject/g0123456789abcdef01234567"
    error_message = "Only this connection's subject may impersonate the scanner, never the whole pool."
  }
}

run "grants_every_read_role_on_every_org" {
  command = plan

  assert {
    condition     = length(google_organization_iam_member.scanner) == 2 * 4
    error_message = "Each org gets each of the four read roles."
  }

  assert {
    condition     = alltrue([for grant in google_organization_iam_member.scanner : !contains(["roles/owner", "roles/editor", "roles/viewer"], grant.role)])
    error_message = "The scanner must never get a broad role."
  }
}

run "looks_an_org_up_by_domain" {
  command = plan

  variables {
    org_ids    = []
    org_domain = "acme.com"
  }

  assert {
    condition     = output.org_ids == tolist(["333"])
    error_message = "org_domain must resolve to its org id."
  }
}

run "waits_only_for_a_project_it_creates" {
  command = plan

  assert {
    condition     = length(time_sleep.host_ready) == 0
    error_message = "An existing host project needs no wait before the pool is created."
  }
}

run "waits_for_a_new_project_before_creating_the_pool" {
  command = plan

  variables {
    host_project_id = null
  }

  assert {
    condition     = length(time_sleep.host_ready) == 1 && time_sleep.host_ready[0].create_duration == "60s"
    error_message = "A project created seconds ago must be given time before its pool is created, or Google refuses the create."
  }
}

run "reports_nothing_without_a_token" {
  command = plan

  variables {
    setup_token = null
  }

  # In a real plan a failed check is only a warning; the run still plans.
  expect_failures = [check.setup_reported]

  assert {
    condition     = length(terraform_data.report_to_parameter) == 0
    error_message = "Without a setup token the module must not call Parameter."
  }
}

run "rejects_a_foreign_connection_id" {
  command = plan

  variables {
    connection_id = "abc' || true || '"
  }

  expect_failures = [var.connection_id]
}

run "creates_its_own_project_inside_the_first_org" {
  command = plan

  variables {
    host_project_id = null
    org_ids         = ["222", "111"]
  }

  assert {
    condition     = google_project.host[0].project_id == "parameter-security-0123456789"
    error_message = "Without host_project_id the module creates a project of Parameter's own, named after the connection."
  }

  assert {
    condition     = google_project.host[0].org_id == "111" && google_project.host[0].folder_id == null
    error_message = "The project must sit inside an org being connected, so domain restricted sharing accepts the scanner."
  }

  assert {
    condition     = google_project.host[0].labels["parameter-connection"] == "g0123456789abcdef01234567"
    error_message = "The project is labelled with its connection."
  }
}

run "creates_a_project_without_a_parent_for_projects_only" {
  command = plan

  variables {
    host_project_id = null
    org_ids         = []
    project_ids     = ["acme-web"]
  }

  assert {
    condition     = google_project.host[0].org_id == null && google_project.host[0].folder_id == null
    error_message = "With no org to connect, Parameter's project has no parent."
  }

  assert {
    condition     = length(google_project_iam_member.scanner) == 4
    error_message = "The picked project gets the four read roles."
  }
}

run "labels_the_project_it_creates_for_the_workspace" {
  command = plan

  variables {
    host_project_id = null
    org_ids         = ["111"]
    workspace_label = "w0123456789012345678901234567890123456789"
  }

  assert {
    condition     = google_project.host[0].labels["parameter-workspace"] == "w0123456789012345678901234567890123456789"
    error_message = "A created host project must carry the workspace label, so a later setup finds it."
  }

  assert {
    condition     = google_project.host[0].labels["parameter-scope"] == "organization"
    error_message = "A host project inside an org must be marked as an organization host."
  }

  assert {
    condition     = google_project.host[0].labels["parameter-connection"] == "g0123456789abcdef01234567"
    error_message = "The connection label must stay."
  }
}

run "refuses_a_workspace_label_parameter_did_not_issue" {
  command = plan

  variables {
    workspace_label = "my-workspace"
  }

  expect_failures = [var.workspace_label]
}

run "refuses_a_setup_with_nothing_to_grant" {
  command = plan

  variables {
    org_ids     = []
    project_ids = []
    folder_ids  = []
  }

  expect_failures = [google_service_account.scanner]
}

run "treats_a_blank_setup_token_as_none" {
  command = plan

  # A pipeline passes a removed secret as an empty string; that must not fail
  # later runs, and must not report with a token Parameter would refuse.
  variables {
    setup_token = "   "
  }

  expect_failures = [check.setup_reported]

  assert {
    condition     = length(terraform_data.report_to_parameter) == 0
    error_message = "A blank token reports nothing."
  }
}

run "reports_with_a_setup_token" {
  command = plan

  variables {
    setup_token = "v1.payload.signature"
  }

  assert {
    condition     = length(terraform_data.report_to_parameter) == 1
    error_message = "With a token the first apply reports to Parameter."
  }
}
