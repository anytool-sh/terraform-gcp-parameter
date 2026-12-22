# Connect Google Cloud to Parameter

## Overview

This gives Parameter read-only access to the Google Cloud orgs you choose, with no keys. In each org it creates a project of Parameter's own, `parameter-security-<id>`, with a workload identity pool, a provider that trusts only your Parameter connection, and a read-only `parameter-scanner` account with four roles: `roles/browser`, `roles/cloudasset.viewer`, `roles/compute.viewer` and `roles/cloudsql.viewer`.

It only adds IAM bindings. It never removes anyone's access and never creates a key.

You need Organization Administrator (or Project Creator plus Organization IAM Admin) on each org. Without an org, you need to be allowed to create projects and to grant roles on the projects you pick.

## Run the setup

Paste the command from the Parameter connect page into the terminal below. It looks like this:

```bash
PARAMETER_CONNECTION_ID=g... PARAMETER_ISSUER_URL=https://... PARAMETER_SETUP_TOKEN=v1... PARAMETER_WORKSPACE_LABEL=w... bash ~/cloudshell_open/terraform-google-parameter/cloud-shell/setup.sh
```

The script lists the orgs you can see. Pick one or more. If you have no org, it lists your projects instead and creates Parameter's project without a parent.

## Return to Parameter

The script tells Parameter what it created, so you paste nothing back. The connect page shows each org as Google applies the grants, usually within 2 minutes and sometimes up to 7.

If an org enforces `iam.workloadIdentityPoolProviders`, the provider step fails until Parameter's issuer URL is added to the allowed values.

## Remove access later

Delete the `parameter-security-<id>` project, or remove the `parameter-scanner` grants, then disconnect in Parameter.
