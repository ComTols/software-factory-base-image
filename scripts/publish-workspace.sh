#!/usr/bin/env bash
# publish-workspace.sh --config /run/factory/config/post-job.json   (phase "publish")
#
# Trusted, credential-bearing publishing phase. The container receives the
# export artifacts (/artifacts, read-only), the trusted post-job
# configuration and repository-specific push credentials. It never receives
# the agent workspace.
#
# For every repository:
#   1. A fresh bare repository is created in a private temporary directory
#      (empty template: no hooks, clean configuration, no agent-controlled
#      files of any kind).
#   2. The ticket branch is imported from the Git bundle with object
#      integrity checks (transfer.fsckObjects). No working tree is checked
#      out and no customer code is executed.
#   3. The imported head is verified: it must descend from the trusted
#      expectedInitialCommit and, when configured, equal expectedFinalCommit.
#   4. The remote ticket branch is inspected with the repository's own
#      credentials. The push happens only as a fast-forward of the remote
#      ticket branch (or creation of the branch); never forced.
#   5. The remote head is re-read to confirm the publication.
#
# Repositories are processed independently. Publishing several repositories
# is not atomic; partial success is reported with exit code 18.

# shellcheck source=lib/common.sh
source /opt/factory/lib/common.sh
# shellcheck source=lib/git.sh
source /opt/factory/lib/git.sh

factory_init publish-workspace publish
git_env_init

load_config publish post-job "$@"
config="${CONFIG}"
if [[ "$(jq -r '.phase' <<<"${config}")" != "publish" ]]; then
  fail_early publish "${EXIT_INVALID_CONFIG}" invalid_configuration "configuration phase must be 'publish'"
fi

run_id="$(jq -r '.runId' <<<"${config}")"
ticket_id="$(jq -r '.ticketId' <<<"${config}")"
branch="$(jq -r '.branch' <<<"${config}")"
repo_count="$(jq '.repositories | length' <<<"${config}")"
readonly BUNDLE_DIR="${ARTIFACTS_DIR}/repositories"

# Safety net: the publishing container must not have the agent workspace.
if [[ -d "${REPOSITORIES_DIR}" && -n "$(find "${REPOSITORIES_DIR}" -mindepth 1 -maxdepth 1 -print -quit 2>/dev/null)" ]]; then
  fail_early publish "${EXIT_RUNTIME_ENVIRONMENT}" workspace_mounted \
    "the agent workspace must not be mounted into the publishing container (${REPOSITORIES_DIR} is not empty)"
fi
for dir in "${ARTIFACTS_DIR}" "${BUNDLE_DIR}"; do
  if ! assert_real_directory "${dir}"; then
    fail_early publish "${EXIT_EXPORT}" artifacts_unavailable "${dir} must be a directory (not a symbolic link)"
  fi
done

# Pre-flight: every repository's credentials must be usable before anything is pushed.
preflight_errors=()
for ((i = 0; i < repo_count; i++)); do
  if ! message="$(git_auth_setup "$(jq -c ".repositories[${i}]" <<<"${config}")")"; then
    preflight_errors+=("repositories/${i}: ${message}")
  fi
done
git_auth_reset
if [[ ${#preflight_errors[@]} -gt 0 ]]; then
  fail_early publish "${EXIT_INVALID_CONFIG}" invalid_configuration "referenced secret files are unusable" \
    "$(printf '%s\n' "${preflight_errors[@]}" | jq -R . | jq -cs .)"
fi

# Git options for every command operating on the private bare repository.
readonly GIT_PUBLISH_ARGS=(
  -c core.hooksPath=/dev/null
  -c transfer.fsckObjects=true
  -c fetch.fsckObjects=true
  -c receive.fsckObjects=true
  -c gc.auto=0
  -c maintenance.auto=false
)

# remote_head <errfile> <url>: prints the remote ticket branch head (empty if absent).
remote_head() {
  local errfile="$1" url="$2" output
  output="$(git_remote "${errfile}" "${GIT_PUBLISH_ARGS[@]}" ls-remote --refs -- "${url}" "refs/heads/${branch}")" || return 1
  awk -v ref="refs/heads/${branch}" '$2 == ref { print $1 }' <<<"${output}"
}

# publish_repository <index> <result-file>
publish_repository() {
  local index="$1" result_file="$2" repo repo_id name url initial expected_final
  repo="$(jq -c ".repositories[${index}]" <<<"${config}")"
  repo_id="$(jq -r '.id' <<<"${repo}")"
  name="$(jq -r '.name' <<<"${repo}")"
  url="$(jq -r '.url' <<<"${repo}")"
  initial="$(jq -r '.expectedInitialCommit' <<<"${repo}")"
  expected_final="$(jq -r '.expectedFinalCommit // empty' <<<"${repo}")"
  local bundle="${BUNDLE_DIR}/${name}.bundle"
  local errfile="${FACTORY_TMP}/git-stderr.${index}"
  local final="" before="" after="" commits="[]" count=0

  record() {
    # record <status> <exit-code> [error-json]
    jq -cn --arg id "${repo_id}" --arg name "${name}" --arg branch "${branch}" --arg status "$1" \
      --argjson exit "$2" --argjson error "${3:-null}" --arg initial "${initial}" --arg final "${final}" \
      --arg before "${before}" --arg after "${after}" --argjson commits "${commits}" --argjson count "${count}" \
      '{id: $id, name: $name, branch: $branch, status: $status, initialCommit: $initial,
        finalCommit: (if $final == "" then null else $final end),
        remoteCommitBefore: (if $before == "" then null else $before end),
        remoteCommitAfter: (if $after == "" then null else $after end),
        commitCount: $count, commits: $commits, _exit: $exit}
       + (if $error != null then {error: $error} else {} end)' >|"${result_file}"
  }
  fail() {
    log_error "repository ${repo_id}: $3"
    record failed "$1" "$(error_json "$2" "$3")"
    exit 0
  }

  log_info "repository ${repo_id}: publishing to ${url} (branch ${branch})"
  [[ -f "${bundle}" && ! -L "${bundle}" ]] ||
    fail "${EXIT_EXPORT}" bundle_missing "bundle ${bundle} is missing or not a regular file"

  git_auth_setup "${repo}" >/dev/null || fail "${EXIT_INVALID_CONFIG}" invalid_credentials "credential material is unusable"
  if repo_allows_insecure_http "${repo}"; then
    log_warn "repository ${repo_id}: allowInsecureHttp is set; Git uses plain HTTP and sends the token to ${url} without TLS (development remotes only)"
  fi

  # 1. Fresh, isolated bare repository.
  local bare
  bare="$(mktemp -d "${FACTORY_TMP}/publish.XXXXXXXX")/repo.git"
  git_run init --quiet --bare --template= -- "${bare}" >&2
  local -a g=(git_run --git-dir="${bare}" "${GIT_PUBLISH_ARGS[@]}")

  # 2. Import the ticket branch from the bundle.
  local heads
  heads="$("${g[@]}" -c protocol.file.allow=always bundle list-heads "${bundle}")" ||
    fail "${EXIT_EXPORT}" bundle_invalid "the bundle cannot be read"
  if [[ "$(awk '{print $2}' <<<"${heads}")" != "refs/heads/${branch}" ]]; then
    fail "${EXIT_REPO_STATE}" bundle_unexpected_refs "the bundle must contain exactly refs/heads/${branch}"
  fi
  # Verification against the empty repository fails if the bundle has prerequisites.
  "${g[@]}" -c protocol.file.allow=always bundle verify --quiet "${bundle}" >&2 ||
    fail "${EXIT_EXPORT}" bundle_invalid "the bundle is invalid or not self-contained (it has prerequisite commits)"
  "${g[@]}" -c protocol.file.allow=always fetch --quiet --no-tags --no-write-fetch-head -- "${bundle}" \
    "refs/heads/${branch}:refs/factory/candidate" >&2 ||
    fail "${EXIT_EXPORT}" bundle_import_failed "importing the bundle failed (integrity check or format error)"
  final="$("${g[@]}" rev-parse --verify "refs/factory/candidate^{commit}")"

  # 3. Verify history against trusted configuration.
  if [[ -n "${expected_final}" && "${final}" != "${expected_final}" ]]; then
    fail "${EXIT_REPO_STATE}" unexpected_final_commit "bundle head ${final} does not match expectedFinalCommit ${expected_final}"
  fi
  "${g[@]}" cat-file -e "${initial}^{commit}" 2>/dev/null ||
    fail "${EXIT_REPO_STATE}" history_rewritten "the bundle does not contain the expected initial commit ${initial}"
  "${g[@]}" merge-base --is-ancestor "${initial}" "${final}" ||
    fail "${EXIT_REPO_STATE}" history_rewritten "bundle head ${final} does not descend from the expected initial commit ${initial}"
  count="$("${g[@]}" rev-list --count "${initial}..${final}")"
  commits="$("${g[@]}" rev-list --max-count=1000 "${initial}..${final}" | jq -R . | jq -cs .)"

  # 4. Inspect the remote ticket branch.
  if ! before="$(remote_head "${errfile}" "${url}")"; then
    before=""
    if [[ "$(classify_git_failure "${errfile}")" == "auth" ]]; then
      fail "${EXIT_GIT_AUTH}" git_authentication_failed "authentication failed while reading ${url}"
    fi
    fail "${EXIT_GIT_FETCH}" git_remote_unavailable "reading the remote branch state from ${url} failed"
  fi

  if [[ "${before}" == "${final}" ]]; then
    after="${before}"
    log_info "repository ${repo_id}: remote branch already points to ${final}; nothing to push"
    record already_published 0
    return 0
  fi
  if [[ -z "${before}" && "${final}" == "${initial}" ]]; then
    log_info "repository ${repo_id}: no new commits and no remote ticket branch; nothing to publish"
    record no_changes 0
    return 0
  fi
  if [[ -n "${before}" ]]; then
    if ! "${g[@]}" cat-file -e "${before}^{commit}" 2>/dev/null || ! "${g[@]}" merge-base --is-ancestor "${before}" "${final}"; then
      fail "${EXIT_PUSH}" remote_branch_diverged \
        "remote branch ${branch} moved to ${before}, which is not an ancestor of ${final}; refusing to push (no rebase, no force-push)"
    fi
  fi

  # Push: explicit refspec without "+", i.e. never forced; tags are not pushed.
  if ! git_remote "${errfile}" --git-dir="${bare}" "${GIT_PUBLISH_ARGS[@]}" push --porcelain --no-verify --no-follow-tags \
    -- "${url}" "refs/factory/candidate:refs/heads/${branch}" >&2; then
    if [[ "$(classify_git_failure "${errfile}")" == "auth" ]]; then
      fail "${EXIT_GIT_AUTH}" git_authentication_failed "authentication failed while pushing to ${url}"
    fi
    fail "${EXIT_PUSH}" git_push_failed "the remote rejected the push of ${final} to ${branch}"
  fi

  # 5. Confirm.
  if ! after="$(remote_head "${errfile}" "${url}")"; then
    after=""
    fail "${EXIT_PUSH}" push_unconfirmed "push reported success, but the remote branch state could not be re-read"
  fi
  if [[ "${after}" != "${final}" ]]; then
    fail "${EXIT_PUSH}" push_unconfirmed "remote branch points to ${after:-nothing} after pushing ${final}"
  fi
  log_info "repository ${repo_id}: published ${final} to ${branch}"
  record published 0
}

result_files=()
for ((i = 0; i < repo_count; i++)); do
  result_file="${FACTORY_TMP}/repo-result.${i}.json"
  fallback="$(jq -c --argjson i "${i}" --arg branch "${branch}" \
    '.repositories[$i] | {id, name, branch: $branch, initialCommit: .expectedInitialCommit, status: "failed",
      error: {code: "internal_error", message: "unexpected failure while publishing the repository; see stderr"}}' <<<"${config}")"
  run_isolated "${result_file}" "${EXIT_PUSH}" "${fallback}" publish_repository "${i}" "${result_file}"
  git_auth_reset
  result_files+=("${result_file}")
done

repositories="$(jq -cs '.' "${result_files[@]}")"
failed_count="$(jq '[.[] | select(.status == "failed")] | length' <<<"${repositories}")"
published_count="$(jq '[.[] | select(.status == "published" or .status == "already_published")] | length' <<<"${repositories}")"
first_failure_code="$(jq '[.[] | select(._exit != 0) | ._exit] | first // 0' <<<"${repositories}")"
repositories="$(jq -c 'map(del(._exit))' <<<"${repositories}")"

if [[ "${failed_count}" -eq 0 ]]; then
  status=success
  exit_code="${EXIT_SUCCESS}"
  error=null
elif [[ "${published_count}" -gt 0 ]]; then
  status=partial_failure
  exit_code="${EXIT_PARTIAL_PUBLISH}"
  error="$(error_json partial_publish_failure "${failed_count} repository(ies) failed while ${published_count} repository(ies) are published; remote branches were not rolled back")"
else
  status=failed
  exit_code="${first_failure_code}"
  error="$(error_json publish_failed "publishing failed for ${failed_count} repository(ies)")"
fi

log_info "publish finished with status ${status}"
emit_result "$(jq -cn --arg runId "${run_id}" --arg ticketId "${ticket_id}" --arg branch "${branch}" --arg status "${status}" \
  --argjson exit "${exit_code}" --argjson error "${error}" --argjson repos "${repositories}" \
  '{schemaVersion: 1, operation: "publish", status: $status, exitCode: $exit, runId: $runId,
    ticketId: $ticketId, branch: $branch, repositories: $repos}
   + (if $error != null then {error: $error} else {} end)')"
exit "${exit_code}"
