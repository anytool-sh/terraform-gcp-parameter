#!/usr/bin/env bash
# Connects Google Cloud to Parameter without keys. Run it from Cloud Shell with
# the command copied from the Parameter connect page, which sets:
#   PARAMETER_CONNECTION_ID  the only identity this setup trusts
#   PARAMETER_ISSUER_URL     Parameter's OIDC issuer (preset when served by Parameter)
#   PARAMETER_SETUP_TOKEN    lets this script tell Parameter what it created
#   PARAMETER_WORKSPACE_LABEL  marks Parameter's project as your workspace's, so
#                              a later setup reuses it instead of making another
#
# For each org you pick it uses a project of Parameter's own inside that org
# (so domain restricted sharing accepts the scanner) holding a workload identity
# pool, a provider pinned to the connection ID and a read-only parameter-scanner
# account, then grants read access on the org. With no org it uses one such
# project without a parent and grants on each project you pick. That project is
# found by its workspace label; one pending deletion is restored, and a new one
# is created only when there is none. Providers left there by earlier Parameter
# setups are removed only after Parameter has accepted this run, and only the
# ones Parameter names as no longer in use. It never uses a project you already
# run, only adds IAM bindings, and creates no keys. Safe to run again.
set -euo pipefail

: "${PARAMETER_CONNECTION_ID:?Copy the command from the Parameter connect page}"
: "${PARAMETER_ISSUER_URL:?Copy the command from the Parameter connect page}"
PARAMETER_SETUP_TOKEN="${PARAMETER_SETUP_TOKEN:-}"
PARAMETER_WORKSPACE_LABEL="${PARAMETER_WORKSPACE_LABEL:-}"
# Optional, for running unattended: org IDs (space separated) or "all", or
# PARAMETER_PROJECTS for projects without an org.
PARAMETER_ORGS="${PARAMETER_ORGS:-}"
PARAMETER_PROJECTS="${PARAMETER_PROJECTS:-}"
# Set by the rerun command Parameter shows for projects the first run could not
# reach: grant the existing scanner on PARAMETER_PROJECTS and change nothing else.
PARAMETER_SCANNER_EMAIL="${PARAMETER_SCANNER_EMAIL:-}"
UNGRANTED=()
GRANTED=()

if ! [[ "$PARAMETER_CONNECTION_ID" =~ ^g[0-9a-f]{24}$ ]]; then
  echo "PARAMETER_CONNECTION_ID does not look like a Parameter connection ID." >&2
  exit 1
fi
# The label goes into gcloud filters and label flags, so only the exact shape
# Parameter issues is accepted.
if [[ -n "$PARAMETER_WORKSPACE_LABEL" ]] && ! [[ "$PARAMETER_WORKSPACE_LABEL" =~ ^w[0-9a-f]{40}$ ]]; then
  echo "PARAMETER_WORKSPACE_LABEL does not look like a Parameter workspace label." >&2
  exit 1
fi
if [[ "$PARAMETER_ISSUER_URL" != https://* ]]; then
  echo "PARAMETER_ISSUER_URL must be an https URL." >&2
  exit 1
fi

# Served by Parameter (curl | bash), the role list arrives in
# PARAMETER_ACCESS_JSON; run from the repo, it is read from scanner-access.json.
if [[ -n "${PARAMETER_ACCESS_JSON:-}" ]]; then
  ACCESS_JSON="$PARAMETER_ACCESS_JSON"
else
  SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
  ACCESS_JSON="$(cat "${SCRIPT_DIR}/../scanner-access.json")"
fi
# Plain read loops rather than mapfile, so this also runs on macOS's bash 3.2.
SCANNER_ROLES=()
while IFS= read -r role; do SCANNER_ROLES+=("$role"); done < <(jq -r '.scannerRoles[]' <<<"$ACCESS_JSON")
HOST_APIS=()
while IFS= read -r api; do HOST_APIS+=("$api"); done < <(jq -r '.hostProjectApis[]' <<<"$ACCESS_JSON")
POOL_ID="parameter"
PROVIDER_ID="conn-${PARAMETER_CONNECTION_ID}"
SCANNER_ID="parameter-scanner"

# A service account created seconds ago is not yet visible to IAM policy
# writes, and concurrent policy edits fail on a stale etag; both clear on retry.
retry() {
  local attempt delay=2
  for attempt in 1 2 3 4 5 6; do
    if "$@"; then return 0; fi
    printf '  retrying in %ss\n' "$delay" >&2
    sleep "$delay"
    delay=$((delay * 2))
  done
  "$@"
}

# The choose_* helpers print one id per line and run in a command
# substitution, where set -e is off, so each failure exits explicitly.
choose_orgs() {
  local orgs
  orgs="$(gcloud organizations list --format='value(name.basename(),displayName)')" || exit 1
  if [[ -z "$orgs" ]]; then
    return
  fi
  echo "Organizations you can see:" >&2
  local index=1
  while IFS=$'\t' read -r org_id display_name; do
    printf '  %d) %s (%s)\n' "$index" "$display_name" "$org_id" >&2
    index=$((index + 1))
  done <<<"$orgs"
  if [[ -n "$PARAMETER_ORGS" ]]; then
    local wanted
    for wanted in $PARAMETER_ORGS; do
      if [[ "$wanted" == "all" ]]; then
        cut -f1 <<<"$orgs"
        return
      fi
      if ! cut -f1 <<<"$orgs" | grep -qx "$wanted"; then
        echo "Organization $wanted is not visible to this account." >&2
        exit 1
      fi
      echo "$wanted"
    done
    return
  fi
  local picks
  read -r -p "Connect which? Numbers separated by spaces, or 'all': " picks </dev/tty || true
  if [[ -z "${picks//[[:space:]]/}" ]]; then
    echo "Nothing chosen; nothing was changed." >&2
    exit 1
  fi
  if [[ "$picks" == "all" ]]; then
    cut -f1 <<<"$orgs"
    return
  fi
  local pick
  for pick in $picks; do
    if ! [[ "$pick" =~ ^[0-9]+$ ]] || ((pick < 1 || pick >= index)); then
      echo "Not a listed number: $pick" >&2
      exit 1
    fi
    sed -n "${pick}p" <<<"$orgs" | cut -f1
  done
}

# For an account with no org: grants go on individual projects instead.
choose_projects() {
  local projects
  projects="$(gcloud projects list --format='value(projectId,name)' --limit=500)" || exit 1
  if [[ -z "$projects" ]]; then
    echo "No organizations or projects are visible to $(gcloud config get-value account 2>/dev/null)." >&2
    exit 1
  fi
  if [[ -n "$PARAMETER_PROJECTS" ]]; then
    local wanted
    for wanted in $PARAMETER_PROJECTS; do
      if ! cut -f1 <<<"$projects" | grep -qx "$wanted"; then
        echo "Project $wanted is not visible to this account." >&2
        exit 1
      fi
      echo "$wanted"
    done
    return
  fi
  echo "No organization is visible, so Parameter connects individual projects. Projects you can see:" >&2
  local index=1
  while IFS=$'\t' read -r project_id display_name; do
    printf '  %d) %s (%s)\n' "$index" "$display_name" "$project_id" >&2
    index=$((index + 1))
  done <<<"$projects"
  local picks pick
  read -r -p "Connect which? Numbers separated by spaces, or 'all': " picks </dev/tty || true
  if [[ "$picks" == "all" ]]; then
    cut -f1 <<<"$projects"
    return
  fi
  for pick in $picks; do
    if ! [[ "$pick" =~ ^[0-9]+$ ]] || ((pick < 1 || pick >= index)); then
      echo "Not a listed number: $pick" >&2
      exit 1
    fi
    sed -n "${pick}p" <<<"$projects" | cut -f1
  done
}

# Eight random hex characters. od reads exactly four bytes, so no stage of the
# pipe is cut off early: `tr </dev/urandom | head` dies of SIGPIPE, which
# pipefail turns into a failed assignment.
random_suffix() {
  od -An -N4 -tx1 /dev/urandom | tr -d ' \n'
}

# Prints the first of Parameter's own projects matching a filter in one
# lifecycle state, or nothing. The state is always named: gcloud lists only
# active projects unless the filter says otherwise. Labels can be copied onto
# any project, so a match only counts when its ID is also one Parameter
# creates; a project of yours carrying the labels is never used or restored.
find_project() {
  local filter="$1" state="$2" matches candidate
  matches="$(gcloud projects list --filter="${filter} AND lifecycleState:${state}" \
    --format='value(projectId)')" || return 1
  while IFS= read -r candidate; do
    if [[ "$candidate" =~ ^parameter-security-[0-9a-f]{8}$ ]]; then
      echo "$candidate"
      return 0
    fi
  done <<<"$matches"
}

# Restores a project Google holds for deletion (it keeps them 30 days) and
# waits until it is active again.
restore_project() {
  local project_id="$1" attempt state
  echo "Restoring project ${project_id}, which was pending deletion" >&2
  gcloud projects undelete "$project_id" --quiet >&2 || return 1
  for attempt in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do
    state="$(gcloud projects describe "$project_id" --format='value(lifecycleState)')" || return 1
    if [[ "$state" == "ACTIVE" ]]; then return 0; fi
    sleep 3
  done
  echo "  ${project_id} is still not active." >&2
  return 1
}

# Adds labels ("key=value,key=value") to a project, keeping the ones it has. gcloud has no
# command for project labels, so this calls Resource Manager directly: read
# the labels, merge, write them back. The token reaches curl through a file
# descriptor, so it never appears in the process list or shell history.
relabel_project() {
  local project_id="$1" new_labels="$2" token body
  token="$(gcloud auth print-access-token)" || return 1
  body="$(curl --fail --silent --show-error \
    -H @<(printf 'Authorization: Bearer %s\n' "$token") \
    "https://cloudresourcemanager.googleapis.com/v3/projects/${project_id}" |
    jq -c --arg labels "$new_labels" \
      '{labels: ((.labels // {}) + ($labels | split(",") | map(split("=") | {(.[0]): .[1]}) | add))}')" ||
    return 1
  curl --fail --silent --show-error -X PATCH \
    -H @<(printf 'Authorization: Bearer %s\n' "$token") \
    -H "Content-Type: application/json" \
    "https://cloudresourcemanager.googleapis.com/v3/projects/${project_id}?updateMask=labels" \
    --data "$body" >/dev/null
}

# Finds, restores or creates Parameter's own host project: inside the org when
# one is given, else without a parent. It is looked for by the workspace label
# first, so a setup made after an earlier one was removed reuses that project,
# then by the connection label, which is all an older setup's project carries.
# A project pending deletion is restored rather than replaced. Project IDs are
# global, so a new one gets a random suffix. Callers run this inside `if`,
# where set -e is off, so every step returns its own failure.
ensure_host_project() {
  local org_id="${1:-}" project_id="" filter parent_filter="" parent_flags=() scope="projects" filters=()
  local labels="parameter-connection=${PARAMETER_CONNECTION_ID}"
  if [[ -n "$org_id" ]]; then
    parent_filter="parent.id=${org_id} AND "
    parent_flags=(--organization="$org_id")
    scope="organization"
  fi
  if [[ -n "$PARAMETER_WORKSPACE_LABEL" ]]; then
    labels="${labels},parameter-workspace=${PARAMETER_WORKSPACE_LABEL},parameter-scope=${scope}"
    filters+=("${parent_filter}labels.parameter-workspace=${PARAMETER_WORKSPACE_LABEL} AND labels.parameter-scope=${scope}")
  fi
  filters+=("${parent_filter}labels.parameter-connection=${PARAMETER_CONNECTION_ID}")

  for filter in "${filters[@]}"; do
    project_id="$(find_project "$filter" ACTIVE)" || return 1
    if [[ -n "$project_id" ]]; then
      # A listing can lag a delete by a while; the project's own state decides.
      if [[ "$(gcloud projects describe "$project_id" --format='value(lifecycleState)')" == "DELETE_REQUESTED" ]]; then
        restore_project "$project_id" || return 1
      fi
      break
    fi
    project_id="$(find_project "$filter" DELETE_REQUESTED)" || return 1
    if [[ -n "$project_id" ]]; then
      restore_project "$project_id" || return 1
      break
    fi
  done

  if [[ -n "$project_id" ]]; then
    echo "Using Parameter's existing project ${project_id}" >&2
    # Relabelling is best effort: the project works without it, but the next
    # run only finds it again by these labels, so a failure is said out loud.
    relabel_project "$project_id" "$labels" ||
      echo "  Could not update the labels on ${project_id}. Run this command again so Parameter finds the project next time." >&2
  else
    project_id="parameter-security-$(random_suffix)"
    echo "Creating project ${project_id}${org_id:+ in org ${org_id}}" >&2
    gcloud projects create "$project_id" "${parent_flags[@]+"${parent_flags[@]}"}" \
      --name="Parameter security" --labels="$labels" --quiet >&2 || return 1
  fi
  echo "$project_id"
}

# Prints, as a JSON array, the connection IDs of the other Parameter providers
# in a host project. Nothing is deleted here: the list goes to Parameter with
# the report, and Parameter answers which of them are stale. Without a
# workspace label, or if they cannot be listed, the list is empty.
list_other_providers() {
  local project_id="$1" providers provider ids=()
  if [[ -z "$PARAMETER_WORKSPACE_LABEL" ]]; then
    echo "[]"
    return
  fi
  providers="$(gcloud iam workload-identity-pools providers list \
    --project="$project_id" --location=global --workload-identity-pool="$POOL_ID" \
    --format='value(name.basename())' 2>/dev/null)" || providers=""
  while IFS= read -r provider; do
    [[ "$provider" =~ ^conn-(g[0-9a-f]{24})$ ]] || continue
    if [[ "${BASH_REMATCH[1]}" != "$PARAMETER_CONNECTION_ID" ]]; then
      ids+=("${BASH_REMATCH[1]}")
    fi
  done <<<"$providers"
  printf '%s\n' "${ids[@]+"${ids[@]}"}" | jq -R . | jq -s 'map(select(. != ""))'
}

# Deletes the providers Parameter named as stale in its answer to an accepted
# report, and their subjects' bindings on the scanner. Only ever called with
# that answer, so a run Parameter refused deletes nothing, and a setup that is
# still in use keeps its provider. The binding goes first, so the old subject
# is cut off even if deleting its provider then fails. A failure here is not
# fatal: the setup is connected either way.
delete_stale_providers() {
  local response="$1" project_id project_number old_id
  while IFS=$'\t' read -r project_id project_number old_id; do
    [[ "$project_id" =~ ^parameter-security-[0-9a-f]{8}$ ]] || continue
    [[ "$project_number" =~ ^[0-9]{1,20}$ ]] || continue
    [[ "$old_id" =~ ^g[0-9a-f]{24}$ ]] || continue
    if [[ "$old_id" == "$PARAMETER_CONNECTION_ID" ]]; then continue; fi
    echo "Removing the provider an earlier Parameter setup left in ${project_id}: conn-${old_id}" >&2
    gcloud iam service-accounts remove-iam-policy-binding \
      "${SCANNER_ID}@${project_id}.iam.gserviceaccount.com" \
      --project="$project_id" --role="roles/iam.workloadIdentityUser" \
      --member="principal://iam.googleapis.com/projects/${project_number}/locations/global/workloadIdentityPools/${POOL_ID}/subject/${old_id}" \
      --condition=None --quiet >/dev/null 2>&1 || true
    gcloud iam workload-identity-pools providers delete "conn-${old_id}" \
      --project="$project_id" --location=global --workload-identity-pool="$POOL_ID" \
      --quiet >&2 || echo "  Could not remove conn-${old_id}; it is unused and can be deleted later." >&2
  done < <(jq -r '.staleProviders[]? | . as $host | .connectionIds[]? | [$host.hostProjectId, $host.hostProjectNumber, .] | @tsv' <<<"$response" 2>/dev/null || true)
}

# Creates the pool, provider, scanner and its single-subject binding in the
# host project, then prints the host project's number. A pool or provider
# Google holds soft-deleted keeps its ID for 30 days, so it is restored rather
# than created. Like ensure_host_project, each step returns its own failure
# because set -e is off.
setup_host() {
  local project_id="$1" project_number scanner_email principal state
  project_number="$(gcloud projects describe "$project_id" --format='value(projectNumber)')" || return 1
  [[ -n "$project_number" ]] || return 1
  scanner_email="${SCANNER_ID}@${project_id}.iam.gserviceaccount.com"
  principal="principal://iam.googleapis.com/projects/${project_number}/locations/global/workloadIdentityPools/${POOL_ID}/subject/${PARAMETER_CONNECTION_ID}"

  echo "Enabling APIs in ${project_id}" >&2
  gcloud services enable "${HOST_APIS[@]}" --project="$project_id" --quiet >&2 || return 1

  state="$(gcloud iam workload-identity-pools describe "$POOL_ID" \
    --project="$project_id" --location=global --format='value(state)' 2>/dev/null)" || state="MISSING"
  if [[ "$state" == "MISSING" ]]; then
    gcloud iam workload-identity-pools create "$POOL_ID" \
      --project="$project_id" --location=global --display-name="Parameter" --quiet >&2 || return 1
  elif [[ "$state" == "DELETED" ]]; then
    gcloud iam workload-identity-pools undelete "$POOL_ID" \
      --project="$project_id" --location=global --quiet >&2 || return 1
  fi
  state="$(gcloud iam workload-identity-pools providers describe "$PROVIDER_ID" \
    --project="$project_id" --location=global \
    --workload-identity-pool="$POOL_ID" --format='value(state)' 2>/dev/null)" || state="MISSING"
  if [[ "$state" == "MISSING" ]]; then
    gcloud iam workload-identity-pools providers create-oidc "$PROVIDER_ID" \
      --project="$project_id" --location=global --workload-identity-pool="$POOL_ID" \
      --display-name="Parameter connection" \
      --issuer-uri="$PARAMETER_ISSUER_URL" \
      --attribute-mapping="google.subject=assertion.sub" \
      --attribute-condition="assertion.sub == '${PARAMETER_CONNECTION_ID}'" \
      --quiet >&2 || return 1
  elif [[ "$state" == "DELETED" ]]; then
    gcloud iam workload-identity-pools providers undelete "$PROVIDER_ID" \
      --project="$project_id" --location=global --workload-identity-pool="$POOL_ID" \
      --quiet >&2 || return 1
  fi

  if ! gcloud iam service-accounts describe "$scanner_email" \
    --project="$project_id" >/dev/null 2>&1; then
    gcloud iam service-accounts create "$SCANNER_ID" --project="$project_id" \
      --display-name="Parameter scanner (read-only)" --quiet >&2 || return 1
  fi
  retry gcloud iam service-accounts add-iam-policy-binding "$scanner_email" \
    --project="$project_id" --role="roles/iam.workloadIdentityUser" \
    --member="$principal" --condition=None --quiet >/dev/null || return 1

  echo "$project_number"
}

# Adds one binding. Returns 2 at once on a permission denial, which no retry
# fixes; retries anything else, such as a scanner too new to be visible yet.
add_binding() {
  local scope="$1" target="$2" member="$3" role="$4" attempt delay=2 output
  for attempt in 1 2 3 4 5 6; do
    if output="$(gcloud "$scope" add-iam-policy-binding "$target" \
      --member="$member" --role="$role" --condition=None --quiet 2>&1 >/dev/null)"; then
      return 0
    fi
    if grep -qiE 'PERMISSION_DENIED|does not have permission|access denied|\b403\b' <<<"$output"; then
      return 2
    fi
    sleep "$delay"
    delay=$((delay * 2))
  done
  printf '%s\n' "$output" >&2
  return 1
}

record_granted() {
  local kind="$1" id="$2"
  GRANTED+=("$(jq -n --arg kind "$kind" --arg id "$id" '{kind: $kind, id: $id}')")
}

record_ungranted() {
  local kind="$1" id="$2" reason="$3"
  UNGRANTED+=("$(jq -n --arg kind "$kind" --arg id "$id" --arg reason "$reason" \
    '{kind: $kind, id: $id, reason: $reason}')")
}

# Grants each read role to the scanner on one org or project. A failure is
# recorded rather than fatal, so one inaccessible project never stops the rest.
grant_scanner() {
  local scope="$1" target="$2" scanner_email="$3" role status kind
  kind="project"
  [[ "$scope" == "organizations" ]] && kind="organization"
  for role in "${SCANNER_ROLES[@]}"; do
    status=0
    add_binding "$scope" "$target" "serviceAccount:${scanner_email}" "$role" || status=$?
    if [[ $status -eq 2 ]]; then
      echo "  No permission to grant roles on ${kind} ${target}; skipping it." >&2
      record_ungranted "$kind" "$target" "permission_denied"
      return 1
    elif [[ $status -ne 0 ]]; then
      echo "  Could not grant roles on ${kind} ${target}; skipping it." >&2
      record_ungranted "$kind" "$target" "failed"
      return 1
    fi
  done
  record_granted "$kind" "$target"
}

# One host for the report. The fourth argument is the JSON array of other
# Parameter providers found in the project, for Parameter to judge.
host_entry() {
  local org_id="$1" project_id="$2" project_number="$3" providers="${4:-[]}"
  if [[ -n "$org_id" ]]; then
    jq -n --arg org "$org_id" --arg project "$project_id" --arg number "$project_number" \
      --argjson providers "$providers" \
      '{gcpOrganizationId: $org, hostProjectId: $project, hostProjectNumber: $number, providerConnectionIds: $providers}'
  else
    jq -n --arg project "$project_id" --arg number "$project_number" \
      --argjson providers "$providers" \
      '{gcpOrganizationId: null, hostProjectId: $project, hostProjectNumber: $number, providerConnectionIds: $providers}'
  fi
}

# Tells Parameter what this run set up. Stale providers are removed only from
# Parameter's answer to an accepted report: if the report is refused or fails,
# the script stops here and nothing is deleted.
report_to_parameter() {
  local orgs_json="$1"
  if [[ -z "$PARAMETER_SETUP_TOKEN" ]]; then
    echo "No setup token set, so Parameter was not told about this setup." >&2
    echo "Send Parameter this: $orgs_json" >&2
    return
  fi
  local body ungranted_json granted_json response
  ungranted_json="$(printf '%s\n' "${UNGRANTED[@]+"${UNGRANTED[@]}"}" | jq -s '.')"
  granted_json="$(printf '%s\n' "${GRANTED[@]+"${GRANTED[@]}"}" | jq -s '.')"
  body="$(jq -n --argjson orgs "$orgs_json" --argjson ungranted "$ungranted_json" \
    --argjson granted "$granted_json" \
    '{mode: "script", orgs: $orgs, ungranted: $ungranted, granted: $granted}')"
  # The token reaches curl through a file descriptor, so it never appears in
  # the process list or shell history.
  if ! response="$(curl --fail-with-body --silent --show-error -X POST \
    "${PARAMETER_ISSUER_URL%/}/setup" \
    -H @<(printf 'Authorization: Bearer %s\n' "$PARAMETER_SETUP_TOKEN") \
    -H "Content-Type: application/json" \
    --data "$body")"; then
    echo "Parameter did not accept this setup:" >&2
    jq -r '.message // empty' <<<"$response" 2>/dev/null >&2 || printf '%s\n' "$response" >&2
    exit 1
  fi
  jq -r '.message // empty' <<<"$response" 2>/dev/null || true
  delete_stale_providers "$response"
}

connect_orgs() {
  local org_id project_id project_number results=()
  for org_id in "$@"; do
    if ! project_id="$(ensure_host_project "$org_id")" || [[ -z "$project_id" ]]; then
      echo "  Could not create or use a host project in org ${org_id}; skipping it." >&2
      record_ungranted organization "$org_id" "permission_denied"
      continue
    fi
    echo "Setting up org ${org_id} in ${project_id}" >&2
    if ! project_number="$(setup_host "$project_id")"; then
      echo "  Could not set up ${project_id}; skipping org ${org_id}." >&2
      record_ungranted organization "$org_id" "permission_denied"
      continue
    fi
    if grant_scanner organizations "$org_id" "${SCANNER_ID}@${project_id}.iam.gserviceaccount.com"; then
      results+=("$(host_entry "$org_id" "$project_id" "$project_number" "$(list_other_providers "$project_id")")")
    fi
  done
  [[ ${#results[@]} -gt 0 ]] || fail_nothing_connected
  report_to_parameter "$(printf '%s\n' "${results[@]+"${results[@]}"}" | jq -s '.')"
}

# Without an org, Parameter's own project has no parent and the picked
# projects are granted one by one.
connect_projects() {
  local host_project project_id project_number granted=0
  if ! host_project="$(ensure_host_project "")" || [[ -z "$host_project" ]] ||
    ! project_number="$(setup_host "$host_project")"; then
    echo "Parameter could not create its own project with this account. Ask someone who can create projects to run this command." >&2
    exit 1
  fi
  for project_id in "$@"; do
    echo "Granting read access on ${project_id}" >&2
    if grant_scanner projects "$project_id" "${SCANNER_ID}@${host_project}.iam.gserviceaccount.com"; then
      granted=$((granted + 1))
    fi
  done
  [[ $granted -gt 0 ]] || fail_nothing_connected
  report_to_parameter "[$(host_entry "" "$host_project" "$project_number" "$(list_other_providers "$host_project")")]"
}

# An admin's rerun for what the first run could not reach: only grants.
grant_existing_scanner() {
  local project_id
  for project_id in "$@"; do
    echo "Granting read access on ${project_id}" >&2
    grant_scanner projects "$project_id" "$PARAMETER_SCANNER_EMAIL" || true
  done
  report_to_parameter "[]"
}

print_ungranted() {
  echo
  echo "Parameter could not be granted access on:"
  printf '%s\n' "${UNGRANTED[@]}" | jq -r '"  - \(.kind) \(.id)" + (if .reason == "permission_denied" then " (you do not have permission to grant roles there)" else "" end)'
  echo
}

# With nothing granted there is nothing for Parameter to wait on, and a first
# report with no orgs has no setup to attach to, so the run stops here.
fail_nothing_connected() {
  print_ungranted
  echo "Nothing was connected, so Parameter was not told about this run. Ask someone"
  echo "with IAM admin on these to run the command from the Parameter connect page."
  exit 1
}

print_summary() {
  if [[ ${#UNGRANTED[@]} -eq 0 ]]; then
    echo "Done. Return to Parameter: it shows progress as Google applies the grants (usually about 2 minutes)."
    return
  fi
  print_ungranted
  echo "Everything else is connected. Ask someone with IAM admin on these to run the"
  echo "command shown under \"Not connected yet\" on the Parameter connect page, then"
  echo "click Check again there."
}

main() {
  local org_ids=() project_ids=() id picked
  if [[ -n "$PARAMETER_SCANNER_EMAIL" ]]; then
    for id in $PARAMETER_PROJECTS; do project_ids+=("$id"); done
    if [[ ${#project_ids[@]} -eq 0 ]]; then
      echo "Set PARAMETER_PROJECTS to the projects to grant." >&2
      exit 1
    fi
    grant_existing_scanner "${project_ids[@]}"
    print_summary
    return
  fi
  # A failed chooser fails the assignment, which set -e turns into an exit,
  # so a bad pick never falls through to the project picker.
  if [[ -z "$PARAMETER_PROJECTS" ]]; then
    picked="$(choose_orgs)"
    for id in $picked; do org_ids+=("$id"); done
  fi
  if [[ ${#org_ids[@]} -gt 0 ]]; then
    connect_orgs "${org_ids[@]}"
  else
    picked="$(choose_projects)"
    for id in $picked; do project_ids+=("$id"); done
    if [[ ${#project_ids[@]} -eq 0 ]]; then
      echo "Nothing chosen; nothing was changed." >&2
      exit 1
    fi
    connect_projects "${project_ids[@]}"
  fi
  print_summary
}

main "$@"
