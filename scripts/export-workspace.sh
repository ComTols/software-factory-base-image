#!/usr/bin/env bash
# export-workspace.sh --config /run/factory/config/post-job.json   (phase "export")
#
# Credential-free export phase. Runs after Claude Code has terminated, in a
# container that mounts the agent workspace and an empty artifact volume at
# /artifacts, but no secrets. For every repository it verifies location,
# branch and history, commits remaining changes (never squashing or
# rewriting agent commits), and writes a self-contained Git bundle of the
# ticket branch to /artifacts/repositories/<name>.bundle. The updated ticket
# Markdown is validated and copied to /artifacts/ticket.md.
#
# The workspace is agent-controlled. This phase is therefore treated as
# untrusted as well: it holds no credentials, and the publishing phase
# re-verifies everything it produces.

# shellcheck source=lib/common.sh
source /opt/factory/lib/common.sh
# shellcheck source=lib/git.sh
source /opt/factory/lib/git.sh

factory_init export-workspace export
git_env_init

config_path="$(parse_config_argument export "$@")"
config="$(validate_config export post-job "${config_path}")"
if [[ "$(jq -r '.phase' <<<"${config}")" != "export" ]]; then
  fail_early export "${EXIT_INVALID_CONFIG}" invalid_configuration "configuration phase must be 'export'"
fi

run_id="$(jq -r '.runId' <<<"${config}")"
ticket_id="$(jq -r '.ticketId' <<<"${config}")"
branch="$(jq -r '.branch' <<<"${config}")"
author_name="$(jq -r '.git.authorName' <<<"${config}")"
author_email="$(jq -r '.git.authorEmail' <<<"${config}")"
commit_message="$(jq -r '.commitMessage' <<<"${config}")"
export_ticket="$(jq -r '.exportTicket' <<<"${config}")"
repo_count="$(jq '.repositories | length' <<<"${config}")"
readonly BUNDLE_DIR="${ARTIFACTS_DIR}/repositories"
readonly MAX_LISTED_COMMITS=1000

# Artifact and workspace checks happen before any modification.
if ! assert_real_directory "${ARTIFACTS_DIR}" || [[ ! -w "${ARTIFACTS_DIR}" ]]; then
  fail_early export "${EXIT_EXPORT}" artifacts_unavailable "${ARTIFACTS_DIR} must be a writable directory (not a symbolic link)"
fi
if [[ -n "$(find "${ARTIFACTS_DIR}" -mindepth 1 -maxdepth 1 -print -quit)" ]]; then
  fail_early export "${EXIT_EXPORT}" artifacts_not_empty "${ARTIFACTS_DIR} must be empty; artifact volumes must not be reused"
fi
for dir in "${WORKSPACE_DIR}" "${REPOSITORIES_DIR}"; do
  if ! assert_real_directory "${dir}"; then
    fail_early export "${EXIT_REPO_STATE}" workspace_invalid "${dir} must be a directory, not a symbolic link"
  fi
done
mkdir -m 0755 -- "${BUNDLE_DIR}"

# Git options that neutralize agent-controlled repository configuration with
# side effects (hooks, fsmonitor, signing, pagers, external diff tools).
readonly GIT_EXPORT_ARGS=(
  -c core.hooksPath=/dev/null
  -c core.fsmonitor=false
  -c core.pager=cat
  -c commit.gpgSign=false
  -c diff.external=
  -c core.untrackedCache=false
  -c status.showUntrackedFiles=all
)

# export_repository <index> <result-file>
export_repository() {
  local index="$1" result_file="$2" repo repo_id name dest initial
  repo="$(jq -c ".repositories[${index}]" <<<"${config}")"
  repo_id="$(jq -r '.id' <<<"${repo}")"
  name="$(jq -r '.name' <<<"${repo}")"
  initial="$(jq -r '.expectedInitialCommit' <<<"${repo}")"
  dest="${REPOSITORIES_DIR}/${name}"

  # fail <exit-code> <error-code> <message>: records the failure and exits the subshell.
  fail() {
    log_error "repository ${repo_id}: $3"
    jq -cn --arg id "${repo_id}" --arg name "${name}" --arg path "${dest}" --arg branch "${branch}" \
      --arg initial "${initial}" --argjson exit "$1" --argjson error "$(error_json "$2" "$3")" \
      '{id: $id, name: $name, path: $path, branch: $branch, initialCommit: $initial, status: "failed",
        error: $error, _exit: $exit}' >|"${result_file}"
    exit 0
  }

  log_info "repository ${repo_id}: exporting ${dest}"
  assert_real_directory "${dest}" ||
    fail "${EXIT_REPO_STATE}" repository_missing "expected repository directory ${dest} is missing or a symbolic link"
  assert_real_directory "${dest}/.git" ||
    fail "${EXIT_REPO_STATE}" repository_invalid "${dest}/.git must be a directory (gitfiles and symbolic links are rejected)"

  # Explicit --git-dir/--work-tree override agent-controlled core.worktree/core.bare.
  local -a g=(git_run --git-dir="${dest}/.git" --work-tree="${dest}" "${GIT_EXPORT_ARGS[@]}")

  local marker
  for marker in MERGE_HEAD CHERRY_PICK_HEAD REVERT_HEAD BISECT_LOG rebase-merge rebase-apply; do
    if [[ -e "${dest}/.git/${marker}" ]]; then
      fail "${EXIT_REPO_STATE}" operation_in_progress "an unfinished Git operation is in progress (${marker})"
    fi
  done

  local head_ref
  head_ref="$("${g[@]}" symbolic-ref --quiet HEAD 2>/dev/null)" || head_ref=""
  [[ "${head_ref}" == "refs/heads/${branch}" ]] ||
    fail "${EXIT_REPO_STATE}" unexpected_branch "expected branch ${branch} to be checked out, found '${head_ref:-detached HEAD}'"

  "${g[@]}" cat-file -e "${initial}^{commit}" 2>/dev/null ||
    fail "${EXIT_REPO_STATE}" history_rewritten "expected initial commit ${initial} no longer exists in the repository"
  "${g[@]}" merge-base --is-ancestor "${initial}" HEAD 2>/dev/null ||
    fail "${EXIT_REPO_STATE}" history_rewritten "branch ${branch} no longer contains the initial commit ${initial} (history was rewritten)"

  # Stage every remaining non-ignored change, including deletions.
  "${g[@]}" add --all -- . >&2 || fail "${EXIT_EXPORT}" stage_failed "staging changes failed"
  local fallback=false
  if ! "${g[@]}" diff --cached --quiet --exit-code; then
    log_info "repository ${repo_id}: committing remaining changes"
    "${g[@]}" -c "user.name=${author_name}" -c "user.email=${author_email}" \
      commit --quiet --no-verify -m "${commit_message}" >&2 ||
      fail "${EXIT_EXPORT}" commit_failed "creating the final commit failed"
    fallback=true
  else
    log_info "repository ${repo_id}: working tree clean; no final commit needed"
  fi
  [[ -z "$("${g[@]}" status --porcelain=v1 --ignore-submodules=none)" ]] ||
    fail "${EXIT_EXPORT}" working_tree_dirty "working tree is not clean after committing"

  local final count commits
  final="$("${g[@]}" rev-parse --verify "refs/heads/${branch}^{commit}")"
  "${g[@]}" merge-base --is-ancestor "${initial}" "${final}" ||
    fail "${EXIT_REPO_STATE}" history_rewritten "final commit does not descend from ${initial}"
  count="$("${g[@]}" rev-list --count "${initial}..${final}")"
  commits="$("${g[@]}" rev-list --max-count="${MAX_LISTED_COMMITS}" "${initial}..${final}" | jq -R . | jq -cs .)"

  local bundle="${BUNDLE_DIR}/${name}.bundle"
  "${g[@]}" bundle create --quiet "${bundle}" "refs/heads/${branch}" >&2 ||
    fail "${EXIT_EXPORT}" bundle_failed "creating the Git bundle failed"
  chmod 0644 -- "${bundle}"
  "${g[@]}" bundle verify --quiet "${bundle}" >&2 ||
    fail "${EXIT_EXPORT}" bundle_failed "the created Git bundle failed verification"

  log_info "repository ${repo_id}: exported ${count} commit(s), head ${final}"
  jq -cn --arg id "${repo_id}" --arg name "${name}" --arg path "${dest}" --arg branch "${branch}" \
    --arg initial "${initial}" --arg final "${final}" --argjson fallback "${fallback}" \
    --argjson count "${count}" --argjson commits "${commits}" \
    --arg bundle "${bundle}" --arg sha "$(sha256_of "${bundle}")" --argjson bytes "$(stat -c %s -- "${bundle}")" \
    '{id: $id, name: $name, path: $path, branch: $branch, status: "exported", initialCommit: $initial,
      finalCommit: $final, fallbackCommitCreated: $fallback, commitCount: $count, commits: $commits,
      bundle: {path: $bundle, sha256: $sha, bytes: $bytes}, _exit: 0}' >|"${result_file}"
}

result_files=()
for ((i = 0; i < repo_count; i++)); do
  result_file="${FACTORY_TMP}/repo-result.${i}.json"
  fallback="$(jq -c --argjson i "${i}" --arg branch "${branch}" \
    '.repositories[$i] | {id, name, branch: $branch, initialCommit: .expectedInitialCommit, status: "failed",
      error: {code: "internal_error", message: "unexpected failure while exporting the repository; see stderr"}}' <<<"${config}")"
  run_isolated "${result_file}" "${EXIT_EXPORT}" "${fallback}" export_repository "${i}" "${result_file}"
  result_files+=("${result_file}")
done
repositories="$(jq -cs '.' "${result_files[@]}")"
first_failure_code="$(jq '[.[] | select(._exit != 0) | ._exit] | first // 0' <<<"${repositories}")"
failed_count="$(jq '[.[] | select(.status == "failed")] | length' <<<"${repositories}")"
repositories="$(jq -c 'map(del(._exit))' <<<"${repositories}")"

# Ticket output.
ticket_failed=0
if [[ "${export_ticket}" == "true" ]]; then
  source_ticket="${FACTORY_META_DIR}/ticket.md"
  target_ticket="${ARTIFACTS_DIR}/ticket.md"
  ticket_error=""
  if ! assert_real_directory "${FACTORY_META_DIR}"; then
    ticket_error="${FACTORY_META_DIR} is missing or a symbolic link"
  elif ! copy_output="$("${FACTORY_PY[@]}" copy-ticket "${source_ticket}" "${target_ticket}")"; then
    ticket_error="$(jq -r '.errors | join("; ")' <<<"${copy_output}" 2>/dev/null || echo "invalid ticket output")"
  fi
  if [[ -n "${ticket_error}" ]]; then
    ticket_failed=1
    log_error "ticket output: ${ticket_error}"
    ticket_json="$(jq -cn --arg path "${source_ticket}" --argjson error "$(error_json invalid_ticket_output "${ticket_error}")" \
      '{status: "failed", path: $path, error: $error}')"
    if [[ "${first_failure_code}" -eq 0 ]]; then first_failure_code="${EXIT_TICKET_OUTPUT}"; fi
  else
    ticket_json="$(jq -cn --arg path "${source_ticket}" --arg out "${target_ticket}" \
      --argjson bytes "$(stat -c %s -- "${target_ticket}")" '{status: "exported", path: $path, outputFile: $out, bytes: $bytes}')"
  fi
else
  ticket_json='{"status":"skipped"}'
fi

if [[ "${failed_count}" -eq 0 && "${ticket_failed}" -eq 0 ]]; then
  status=success
  exit_code="${EXIT_SUCCESS}"
  error=null
else
  status=failed
  exit_code="${first_failure_code}"
  message="export failed for ${failed_count} repository(ies)"
  if [[ "${ticket_failed}" -eq 1 ]]; then message="${message}; ticket output is invalid"; fi
  error="$(error_json export_failed "${message}")"
fi

document="$(jq -cn --arg runId "${run_id}" --arg ticketId "${ticket_id}" --arg branch "${branch}" --arg status "${status}" \
  --argjson exit "${exit_code}" --argjson error "${error}" --argjson ticket "${ticket_json}" --argjson repos "${repositories}" \
  '{schemaVersion: 1, operation: "export", status: $status, exitCode: $exit, runId: $runId,
    ticketId: $ticketId, branch: $branch, repositories: $repos, ticket: $ticket}
   + (if $error != null then {error: $error} else {} end)')"
jq . <<<"${document}" >"${ARTIFACTS_DIR}/export-result.json"
chmod 0644 -- "${ARTIFACTS_DIR}/export-result.json"
log_info "export finished with status ${status}"
emit_result "${document}"
exit "${exit_code}"
