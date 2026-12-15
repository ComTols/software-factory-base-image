#!/usr/bin/env bash
# Shared helpers for Software Factory infrastructure scripts.
#
# Conventions:
#   * Exactly one JSON result document is written to the original stdout
#     (file descriptor 3 after factory_init). Everything else, including the
#     output of every Git command, goes to stderr.
#   * Shell tracing is never enabled: these scripts may run with credentials.
#   * No eval, no interpolation of untrusted strings into shell code.

# shellcheck disable=SC2034  # exit code constants are used by sourcing scripts

set -o errexit -o nounset -o pipefail -o noclobber
set +o xtrace
shopt -s inherit_errexit 2>/dev/null || true

readonly EXIT_SUCCESS=0
readonly EXIT_INTERNAL=1
readonly EXIT_USAGE=2
readonly EXIT_INVALID_CONFIG=10
readonly EXIT_WORKSPACE=11
readonly EXIT_GIT_AUTH=12
readonly EXIT_GIT_FETCH=13
readonly EXIT_REPO_STATE=14
readonly EXIT_EXPORT=15
readonly EXIT_PUSH=16
readonly EXIT_TICKET_OUTPUT=17
readonly EXIT_PARTIAL_PUBLISH=18
readonly EXIT_SANDBOX_UNAVAILABLE=20
readonly EXIT_RUNTIME_ENVIRONMENT=21

readonly FACTORY_HOME=/opt/factory
readonly FACTORY_LIB="${FACTORY_HOME}/lib"
readonly FACTORY_PY=(/usr/bin/python3 -I "${FACTORY_LIB}/factory_config.py")
readonly WORKSPACE_DIR=/workspace
readonly REPOSITORIES_DIR=/workspace/repositories
readonly FACTORY_META_DIR=/workspace/.factory
readonly ARTIFACTS_DIR=/artifacts

FACTORY_COMPONENT="${FACTORY_COMPONENT:-factory}"
FACTORY_TMP=""
FACTORY_RESULT_WRITTEN=0

log() {
  local level="$1"
  shift
  printf '[%s] %s %s: %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "${FACTORY_COMPONENT}" "${level}" "$*" >&2
}
log_info() { log INFO "$@"; }
log_warn() { log WARN "$@"; }
log_error() { log ERROR "$@"; }

factory_cleanup() {
  if [[ -n "${FACTORY_TMP}" && -d "${FACTORY_TMP}" ]]; then
    rm -rf -- "${FACTORY_TMP}" || true
  fi
}

# EXIT trap: guarantees that a result document is written even when a
# command fails unexpectedly under errexit.
factory_on_exit() {
  local status=$?
  if [[ "${FACTORY_RESULT_WRITTEN}" != "1" && -n "${FACTORY_OPERATION:-}" ]]; then
    log_error "unexpected internal failure (status ${status})"
    FACTORY_RESULT_WRITTEN=1
    jq -cn --arg op "${FACTORY_OPERATION}" --argjson exit "${EXIT_INTERNAL}" \
      '{schemaVersion: 1, operation: $op, status: "failed", exitCode: $exit, runId: null, repositories: [],
        error: {code: "internal_error", message: "unexpected internal failure; see stderr for diagnostics"}}' >&3 || true
    factory_cleanup
    exit "${EXIT_INTERNAL}"
  fi
  factory_cleanup
  exit "${status}"
}

factory_on_signal() {
  local signal="$1" code="$2"
  trap - EXIT INT TERM HUP
  log_error "received SIG${signal}; aborting"
  if [[ "${FACTORY_RESULT_WRITTEN}" != "1" && -n "${FACTORY_OPERATION:-}" ]]; then
    FACTORY_RESULT_WRITTEN=1
    jq -cn --arg op "${FACTORY_OPERATION}" --argjson exit "${code}" --arg sig "SIG${signal}" \
      '{schemaVersion: 1, operation: $op, status: "failed", exitCode: $exit, runId: null, repositories: [],
        error: {code: "interrupted", message: ("operation interrupted by " + $sig + "; the state of the workspace or remote branches may be incomplete")}}' >&3 || true
  fi
  factory_cleanup
  exit "${code}"
}

# factory_init <component> <operation>
# Sets up stdout redirection, a private temporary directory and traps.
factory_init() {
  FACTORY_COMPONENT="$1"
  FACTORY_OPERATION="$2"
  umask 0022
  exec 3>&1 1>&2
  if [[ "$(id -u)" == "0" ]]; then
    log_error "refusing to run as root; run the container as the agent user (1000:1000)"
    exit "${EXIT_RUNTIME_ENVIRONMENT}"
  fi
  FACTORY_TMP="$(mktemp -d "${TMPDIR:-/tmp}/factory.XXXXXXXX")"
  chmod 0700 "${FACTORY_TMP}"
  # Never operate relative to an inherited (possibly agent-controlled) working directory.
  cd -- "${FACTORY_TMP}"
  trap factory_on_exit EXIT
  trap 'factory_on_signal INT 130' INT
  trap 'factory_on_signal TERM 143' TERM
  trap 'factory_on_signal HUP 129' HUP
}

# emit_result <json>
# Writes the final result document to the original stdout exactly once.
emit_result() {
  if [[ "${FACTORY_RESULT_WRITTEN}" == "1" ]]; then
    log_error "internal error: result already written"
    return 0
  fi
  FACTORY_RESULT_WRITTEN=1
  printf '%s\n' "$1" >&3
}

# error_json <code> <message> [details-json-array]
error_json() {
  local details="${3:-[]}"
  jq -cn --arg code "$1" --arg message "$2" --argjson details "${details}" \
    'if ($details | length) > 0 then {code: $code, message: $message, details: $details} else {code: $code, message: $message} end'
}

# fail_early <operation> <exit-code> <error-code> <message> [details-json-array]
# Emits a failure result for errors that occur before per-repository processing.
fail_early() {
  local operation="$1" exit_code="$2" code="$3" message="$4" details="${5:-[]}"
  log_error "${message}"
  if [[ "${details}" != "[]" ]]; then
    jq -r '.[]' <<<"${details}" | while IFS= read -r line; do log_error "  ${line}"; done
  fi
  emit_result "$(jq -cn --arg op "${operation}" --argjson exit "${exit_code}" \
    --argjson error "$(error_json "${code}" "${message}" "${details}")" \
    '{schemaVersion: 1, operation: $op, status: "failed", exitCode: $exit, runId: null, repositories: [], error: $error}')"
  exit "${exit_code}"
}

# parse_config_argument <operation> "$@"
# Accepts exactly: --config <path>. Prints the path.
parse_config_argument() {
  local operation="$1"
  shift
  if [[ $# -ne 2 || "$1" != "--config" ]]; then
    fail_early "${operation}" "${EXIT_USAGE}" usage_error "usage: --config <absolute-path-to-json>"
  fi
  if [[ "$2" != /* ]]; then
    fail_early "${operation}" "${EXIT_USAGE}" usage_error "the configuration path must be absolute: $2"
  fi
  printf '%s' "$2"
}

# validate_config <operation> <kind> <path>
# Validates a configuration file and prints the normalized JSON document.
validate_config() {
  local operation="$1" kind="$2" path="$3" output status=0
  output="$("${FACTORY_PY[@]}" validate "${kind}" "${path}")" || status=$?
  if [[ "${status}" -ne 0 ]]; then
    local details
    details="$(jq -c '.errors // ["configuration validation failed"]' <<<"${output}" 2>/dev/null || echo '["configuration validation failed"]')"
    fail_early "${operation}" "${EXIT_INVALID_CONFIG}" invalid_configuration "configuration file is invalid: ${path}" "${details}"
  fi
  printf '%s' "${output}"
}

# check_secret_file <path>: returns 0 if the secret file is usable, otherwise
# prints the validation error message and returns non-zero.
check_secret_file() {
  local output status=0
  output="$("${FACTORY_PY[@]}" check-secret-file "$1")" || status=$?
  if [[ "${status}" -ne 0 ]]; then
    jq -r '.errors | join("; ")' <<<"${output}" 2>/dev/null || echo "invalid secret file"
    return 1
  fi
}

# assert_real_directory <path>: the path exists, is a directory and no
# component of it is a symbolic link.
assert_real_directory() {
  local path="$1" resolved
  [[ -d "${path}" && ! -L "${path}" ]] || return 1
  resolved="$(realpath -e -- "${path}" 2>/dev/null)" || return 1
  [[ "${resolved}" == "${path}" ]]
}

# run_isolated <result-file> <fallback-exit-code> <fallback-json> <function> [args...]
# Runs a per-repository function in a subshell with errexit in effect. The
# function writes its result document to <result-file>. If the subshell
# fails without writing a result, <fallback-json> (a repository result with
# status "failed") is written instead.
run_isolated() {
  local result_file="$1" fallback_exit="$2" fallback="$3"
  shift 3
  local status=0
  set +o errexit
  (
    set -o errexit
    trap - EXIT INT TERM HUP
    "$@"
  )
  status=$?
  set -o errexit
  if [[ ! -s "${result_file}" ]]; then
    log_error "internal failure while processing a repository (status ${status})"
    jq -c --argjson exit "${fallback_exit}" '. + {_exit: $exit}' <<<"${fallback}" >|"${result_file}"
  fi
  return 0
}

sha256_of() {
  sha256sum -- "$1" | cut -d' ' -f1
}
