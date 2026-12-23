# Parameter for Google Cloud

Gives Parameter read-only access to Google Cloud orgs, folders or projects without any keys.

It creates a project of Parameter's own (`parameter-security-<connection>`, inside the first org you connect, or with no parent when you connect only projects), holding:

- a workload identity pool and an OIDC provider that trusts Parameter's issuer, pinned to your connection ID, so no other Parameter customer can use it
- a `parameter-scanner` service account with four read-only roles: `roles/browser`, `roles/cloudasset.viewer`, `roles/compute.viewer`, `roles/cloudsql.viewer`
- `roles/iam.workloadIdentityUser` on that account for your connection's subject only, never the whole pool

Grants use `*_iam_member` resources, so applying or destroying this module never removes anyone else's access. Nothing here creates a key.

## Usage

Copy the values from the Parameter connect page.

```hcl
module "parameter" {
  source = "github.com/anytool-sh/terraform-google-parameter?ref=fac3617513306544109682d27213f14208cd4c2b" # v1.0.0

  connection_id = "g0123456789abcdef01234567"
  issuer_url    = "https://app.parameter.ai/api/gcp-identity"
  setup_token   = var.parameter_setup_token
  org_domain    = "acme.com"
}
```

With `setup_token` set, `terraform apply` tells Parameter which project it created, so you paste nothing back. Only the first apply needs it, and any apply after you change the orgs: other plans, CI runs and removals never use it, and without it, or with it blank, Terraform prints a warning rather than failing. Such a plan also lists `report_to_parameter` as removed: that is only Terraform's record of the report, and changes nothing in Google Cloud. The token expires 7 days after it was issued; open the connect page again for a new one.

| Input                       | Use                                                                                           |
| --------------------------- | --------------------------------------------------------------------------------------------- |
| `org_ids` / `org_domain`    | Grant on whole orgs. Several orgs from one call are connected as one org-less setup.          |
| `folder_ids`, `project_ids` | Grant on part of an org, or on projects with no org.                                          |
| `host_project_parent`       | Put Parameter's project under a different org or folder.                                      |
| `host_project_id`           | Use an existing project instead. Not recommended: Parameter's resources then share a project. |
| `workspace_label`           | Marks the created project as your Parameter workspace's, so a later setup reuses it.          |

When your workspace already has a Parameter project, the connect page names it. Pass it as `host_project_id`: Terraform cannot restore a project that is pending deletion, and would otherwise create a second one. Resources in it that this Terraform did not create (the `parameter` pool, its provider, the scanner) have to be imported into your state first.

## Cloud Shell

`cloud-shell/setup.sh` creates the same resources with `gcloud`, in a project of Parameter's own per org you pick (inside that org, so domain restricted sharing accepts the scanner), or one without a parent when you have no org. With `PARAMETER_WORKSPACE_LABEL` set, as the connect page's command does, it reuses the project your workspace already has, restores it when it is pending deletion, and, once Parameter has accepted the run, removes the providers Parameter names as left by setups it no longer holds. Open it from the Parameter connect page with **Open in Cloud Shell**; `cloud-shell/tutorial.md` walks through it. For an unattended run set `PARAMETER_ORGS` (org IDs or `all`) or `PARAMETER_PROJECTS`.

## Domain restricted sharing

Orgs created on or after May 3, 2024 enforce `iam.allowedPolicyMemberDomains` by default. The scanner lives in the host project, so it is accepted in that project's own org. Granting it on a different org only works if that org allows the host project's org; otherwise call the module once per org, with `host_project_parent` set to that org.

If your org enforces `iam.workloadIdentityPoolProviders` or `iam.managed.workloadIdentityPoolProviders`, add Parameter's issuer URL to the allowed values first.

## Removing access

Never run `terraform destroy` for this: in a root that manages anything else, it would destroy that too. Remove only Parameter's resources:

```sh
terraform state rm 'module.parameter.google_project.host[0]'
# delete the module "parameter" block, then:
terraform plan    # check it removes only module.parameter resources
terraform apply
gcloud projects delete parameter-security-<connection>
```

Parameter's project is created with `deletion_policy = "PREVENT"`, so it is taken out of Terraform's state first and deleted with `gcloud`. The apply removes the pool, provider, scanner and every role grant on your orgs, folders and projects. Then disconnect in Parameter; Parameter also stops signing for a connection as soon as it is disconnected. With `host_project_id` set, the module created no project: skip the `state rm` and `gcloud` steps.
