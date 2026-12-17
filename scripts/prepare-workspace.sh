#!/usr/bin/env bash
# prepare-workspace.sh --config /run/factory/config/job.json
#
# Trusted, credential-bearing preparation phase. Clones every configured
# repository with its own credentials into /workspace/repositories/<name>,
# checks out (or creates) the ticket branch, removes every trace of
# authentication material, writes /workspace/.factory/ticket.md and the
# sanitized /workspace/.factory/context.json, and prints a JSON result.
#
# Claude Code is never started in this phase.

# shellcheck source=lib/common.sh
source /opt/factory/lib/common.sh
# shellcheck source=lib/git.sh
source /opt/factory/lib/git.sh

factory_init prepare-workspace prepare
git_env_init

load_config prepare initialization "$@"
config="${CONFIG}"

run_id="$(jq -r '.runId' <<<"${config}")"
ticket_id="$(jq -r '.ticket.id' <<<"${config}")"
ticket_title="$(jq -r '.ticket.title' <<<"${config}")"
branch="$(jq -r '.ticket.branch' <<<"${config}")"
branch_source="$(jq -r '.ticket.branchSource' <<<"${config}")"
description_file="$(jq -r '.ticket.descriptionFile // empty' <<<"${config}")"
author_name="$(jq -r '.git.authorName' <<<"${config}")"
author_email="$(jq -r '.git.authorEmail' <<<"${config}")"
repo_count="$(jq '.repositories | length' <<<"${config}")"

# result <status> <exit-code> [error-json] [ticket-json]
result() {
  local status="$1" exit_code="$2" error="${3:-null}" ticket="${4:-null}"
  jq -cn --arg runId "${run_id}" --arg ticketId "${ticket_id}" --arg branch "${branch}" \
    --arg branchSource "${branch_source}" --arg status "${status}" --argjson exit "${exit_code}" \
    --argjson error "${error}" --argjson ticket "${ticket}" --argjson repos "$(repo_results_json)" \
    '{schemaVersion: 1, operation: "prepare", status: $status, exitCode: $exit, runId: $runId,
      ticketId: $ticketId, branch: $branch, branchSource: $branchSource, repositories: $repos}
     + (if $error != null then {error: $error} else {} end)
     + (if $ticket != null then {ticket: $ticket, context: {path: "/workspace/.factory/context.json"}} else {} end)'
}

declare -a REPO_RESULTS=()
repo_results_json() {
  if [[ ${#REPO_RESULTS[@]} -eq 0 ]]; then
    echo '[]'
  else
    printf '%s\n' "${REPO_RESULTS[@]}" | jq -cs '.'
  fi
}

# abort <exit-code> <error-code> <message> [details-json]
abort() {
  local exit_code="$1" code="$2" message="$3" details="${4:-[]}"
  log_error "${message}"
  local index
  for ((index = ${#REPO_RESULTS[@]}; index < repo_count; index++)); do
    REPO_RESULTS+=("$(jq -c --argjson i "${index}" '.repositories[$i] | {id, name, path, branch: $ENV.FACTORY_BRANCH, baseBranch, status: "not_attempted"}' <<<"${config}")")
  done
  emit_result "$(result failed "${exit_code}" "$(error_json "${code}" "${message}" "${details}")")"
  exit "${exit_code}"
}
export FACTORY_BRANCH="${branch}"

log_info "run ${run_id}: preparing ${repo_count} repository(ies) for ticket ${ticket_id} on branch ${branch} (${branch_source})"

# ---------------------------------------------------------------------------
# Pre-flight checks (no side effects).
# ---------------------------------------------------------------------------
preflight_errors=()
for ((i = 0; i < repo_count; i++)); do
  repo="$(jq -c ".repositories[${i}]" <<<"${config}")"
  if ! message="$(git_auth_setup "${repo}")"; then
    preflight_errors+=("repositories/${i}: ${message}")
  fi
done
if [[ -n "${description_file}" ]]; then
  if [[ ! -f "${description_file}" || -L "${description_file}" ]]; then
    preflight_errors+=("ticket/descriptionFile: not a regular file: ${description_file}")
  fi
fi
if [[ ${#preflight_errors[@]} -gt 0 ]]; then
  abort "${EXIT_INVALID_CONFIG}" invalid_configuration "referenced configuration or secret files are unusable" \
    "$(printf '%s\n' "${preflight_errors[@]}" | jq -R . | jq -cs .)"
fi

if ! assert_real_directory "${WORKSPACE_DIR}" || [[ ! -w "${WORKSPACE_DIR}" ]]; then
  abort "${EXIT_WORKSPACE}" workspace_unavailable "${WORKSPACE_DIR} must be a writable directory (not a symbolic link)"
fi
for dir in "${REPOSITORIES_DIR}" "${FACTORY_META_DIR}"; do
  if [[ -e "${dir}" || -L "${dir}" ]]; then
    if ! assert_real_directory "${dir}"; then
      abort "${EXIT_WORKSPACE}" workspace_invalid "${dir} must be a directory, not a symbolic link"
    fi
    if [[ -n "$(find "${dir}" -mindepth 1 -maxdepth 1 -print -quit)" ]]; then
      abort "${EXIT_WORKSPACE}" workspace_not_empty "${dir} is not empty; workspaces must not be reused across runs"
    fi
  fi
done
mkdir -p -- "${REPOSITORIES_DIR}" "${FACTORY_META_DIR}"
chmod 0755 -- "${REPOSITORIES_DIR}" "${FACTORY_META_DIR}"

mapfile -t secret_patterns < <(secret_pattern_files "${config}")

# ---------------------------------------------------------------------------
# Repositories.
# ---------------------------------------------------------------------------
prepare_repository() {
  local index="$1" repo name repo_id url base dest errfile
  repo="$(jq -c ".repositories[${index}]" <<<"${config}")"
  repo_id="$(jq -r '.id' <<<"${repo}")"
  name="$(jq -r '.name' <<<"${repo}")"
  url="$(jq -r '.url' <<<"${repo}")"
  base="$(jq -r '.baseBranch' <<<"${repo}")"
  dest="${REPOSITORIES_DIR}/${name}"
  errfile="${FACTORY_TMP}/git-stderr.${index}"

  repo_failure() {
    local exit_code="$1" code="$2" message="$3"
    REPO_RESULTS+=("$(jq -cn --arg id "${repo_id}" --arg name "${name}" --arg path "${dest}" --arg branch "${branch}" \
      --arg base "${base}" --argjson error "$(error_json "${code}" "${message}")" \
      '{id: $id, name: $name, path: $path, branch: $branch, baseBranch: $base, status: "failed", error: $error}')")
    abort "${exit_code}" "${code}" "repository ${repo_id}: ${message}"
  }

  log_info "repository ${repo_id}: cloning into ${dest}"
  if [[ -e "${dest}" || -L "${dest}" ]]; then
    repo_failure "${EXIT_WORKSPACE}" destination_exists "destination already exists: ${dest}"
  fi
  if ! git_auth_setup "${repo}" >/dev/null; then
    repo_failure "${EXIT_INVALID_CONFIG}" invalid_credentials "credential material is unusable"
  fi
  if repo_allows_insecure_http "${repo}"; then
    log_warn "repository ${repo_id}: allowInsecureHttp is set; Git uses plain HTTP and sends the token to ${url} without TLS (development remotes only)"
  fi

  if ! git_remote "${errfile}" clone --quiet --no-checkout --origin origin --no-recurse-submodules -- "${url}" "${dest}"; then
    if [[ "$(classify_git_failure "${errfile}")" == "auth" ]]; then
      repo_failure "${EXIT_GIT_AUTH}" git_authentication_failed "authentication failed while cloning ${url}"
    fi
    repo_failure "${EXIT_GIT_FETCH}" git_clone_failed "cloning ${url} failed"
  fi

  if ! assert_real_directory "${dest}" || ! assert_real_directory "${dest}/.git"; then
    repo_failure "${EXIT_WORKSPACE}" workspace_invalid "clone did not produce a regular repository at ${dest}"
  fi

  local -a git_local=(git_run -C "${dest}")
  if ! "${git_local[@]}" rev-parse --verify --quiet "refs/remotes/origin/${base}^{commit}" >/dev/null; then
    repo_failure "${EXIT_REPO_STATE}" base_branch_not_found "base branch '${base}' does not exist on the remote"
  fi

  local branch_existed=false
  if "${git_local[@]}" rev-parse --verify --quiet "refs/remotes/origin/${branch}^{commit}" >/dev/null; then
    branch_existed=true
    log_info "repository ${repo_id}: ticket branch ${branch} exists remotely; checking it out"
    if ! git_remote "${errfile}" -C "${dest}" checkout --quiet -b "${branch}" --track "origin/${branch}" --; then
      repo_failure "${EXIT_REPO_STATE}" checkout_failed "checking out existing branch ${branch} failed"
    fi
  else
    log_info "repository ${repo_id}: creating ticket branch ${branch} from origin/${base}"
    if ! git_remote "${errfile}" -C "${dest}" checkout --quiet --no-track -b "${branch}" "origin/${base}" --; then
      repo_failure "${EXIT_REPO_STATE}" checkout_failed "creating branch ${branch} from ${base} failed"
    fi
  fi

  # Local identity and push protection. The agent commits locally; publishing
  # happens exclusively in the trusted publishing phase.
  "${git_local[@]}" config --local user.name "${author_name}"
  "${git_local[@]}" config --local user.email "${author_email}"
  "${git_local[@]}" config --local remote.origin.pushurl "PUSH-DISABLED--publishing-is-performed-by-the-software-factory"
  "${git_local[@]}" config --local advice.detachedHead false

  # Assert that no authentication material was persisted.
  if "${git_local[@]}" config --local --name-only --get-regexp '^(credential\.|http\..*extraheader|url\..*insteadof|core\.askpass|core\.sshcommand)' >/dev/null 2>&1; then
    repo_failure "${EXIT_WORKSPACE}" credential_leak_detected "authentication-related configuration found in ${dest}/.git/config"
  fi
  if [[ "$("${git_local[@]}" remote get-url origin)" != "${url}" ]]; then
    repo_failure "${EXIT_WORKSPACE}" credential_leak_detected "unexpected remote URL in ${dest}/.git/config"
  fi
  if [[ ${#secret_patterns[@]} -gt 0 ]] && path_contains_secret "${dest}/.git" "${secret_patterns[@]}"; then
    repo_failure "${EXIT_WORKSPACE}" credential_leak_detected "a configured token was found below ${dest}/.git"
  fi

  local initial_commit
  initial_commit="$("${git_local[@]}" rev-parse --verify "HEAD^{commit}")"
  log_info "repository ${repo_id}: prepared at ${initial_commit}"
  REPO_RESULTS+=("$(jq -cn --arg id "${repo_id}" --arg name "${name}" --arg path "${dest}" --arg branch "${branch}" \
    --arg base "${base}" --argjson existed "${branch_existed}" --arg commit "${initial_commit}" \
    '{id: $id, name: $name, path: $path, branch: $branch, baseBranch: $base, status: "prepared",
      branchExisted: $existed, initialCommit: $commit}')")
  git_auth_reset
}

for ((i = 0; i < repo_count; i++)); do
  prepare_repository "${i}"
done

# ---------------------------------------------------------------------------
# Ticket and context.
# ---------------------------------------------------------------------------
ticket_target="${FACTORY_META_DIR}/ticket.md"
if [[ -n "${description_file}" ]]; then
  if ! copy_output="$("${FACTORY_PY[@]}" copy-ticket "${description_file}" "${ticket_target}")"; then
    abort "${EXIT_INVALID_CONFIG}" invalid_ticket_description "ticket description file is invalid" \
      "$(jq -c '.errors // []' <<<"${copy_output}" 2>/dev/null || echo '[]')"
  fi
else
  printf '# %s: %s\n\n_No ticket description was provided._\n' "${ticket_id}" "${ticket_title}" >"${ticket_target}"
fi
chmod 0644 -- "${ticket_target}"

context_file="${FACTORY_META_DIR}/context.json"
jq -n --arg runId "${run_id}" --arg id "${ticket_id}" --arg title "${ticket_title}" --arg branch "${branch}" \
  --argjson repos "$(repo_results_json)" \
  '{
     schemaVersion: 1,
     runId: $runId,
     ticket: {id: $id, title: $title, branch: $branch, file: "/workspace/.factory/ticket.md"},
     workspace: {
       root: "/workspace",
       repositoriesDirectory: "/workspace/repositories",
       workingDirectory: "/workspace",
       factoryDirectory: "/workspace/.factory"
     },
     repositories: [$repos[] | {id, name, path, branch, baseBranch, branchExisted, initialCommit}]
   }' >"${context_file}"
chmod 0444 -- "${context_file}"

if [[ ${#secret_patterns[@]} -gt 0 ]] && path_contains_secret "${FACTORY_META_DIR}" "${secret_patterns[@]}"; then
  abort "${EXIT_WORKSPACE}" credential_leak_detected "a configured token was found in ${FACTORY_META_DIR}"
fi

ticket_json="$(jq -cn --arg path "${ticket_target}" --argjson bytes "$(stat -c %s -- "${ticket_target}")" \
  '{status: "written", path: $path, bytes: $bytes}')"
log_info "workspace prepared successfully"
emit_result "$(result success "${EXIT_SUCCESS}" null "${ticket_json}")"
exit "${EXIT_SUCCESS}"
