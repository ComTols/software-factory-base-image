#!/usr/bin/env bash
# /opt/factory/bin/entrypoint.sh <mode> [arguments]
#
# Execution modes (one per container; nothing keeps running afterwards):
#
#   prepare --config <file>     Trusted workspace preparation (clone credentials).
#   agent [--] [claude-args]    Automated Claude Code run in a prepared workspace.
#   profile [--] [claude-args]  Interactive Claude Code session (login, config, ...).
#   post-job --config <file>    Export (credential-free) or publish (trusted) phase.
#   branch-name --ticket-id <id> --title <title>
#                               Prints the derived ticket branch name as JSON.
#   info                        Prints image and tool version information as JSON.
#   help                        Prints this help.
#
# Arguments are never evaluated by a shell. Claude Code arguments are passed
# through verbatim as separate argv elements.
#
# Environment variables (set by the Orchestrator; not secret):
#   FACTORY_AGENT_SANDBOX         strict (default) | weak | off
#   FACTORY_AGENT_ALLOWED_DOMAINS comma-separated extra hosts for the agent
#                                 sandbox network allowlist (e.g. "git.example.com,*.corp.example")

set -o errexit -o nounset -o pipefail
set +o xtrace

readonly EXIT_USAGE=2
readonly EXIT_INVALID_CONFIG=10
readonly EXIT_SANDBOX_UNAVAILABLE=20
readonly EXIT_RUNTIME_ENVIRONMENT=21
readonly BIN=/opt/factory/bin
readonly AGENT_SETTINGS_TEMPLATE=/opt/factory/defaults/claude/agent-settings.json
readonly CLAUDE=/usr/local/bin/claude

err() {
  printf '[%s] entrypoint ERROR: %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$*" >&2
}
info() {
  printf '[%s] entrypoint INFO: %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$*" >&2
}

usage() {
  sed -n '2,24p' "$0" | sed 's/^# \{0,1\}//'
}

require_non_root() {
  if [[ "$(id -u)" == "0" ]]; then
    err "refusing to run as root; start the container with --user 1000:1000"
    exit "${EXIT_RUNTIME_ENVIRONMENT}"
  fi
}

dir_has_entries() {
  [[ -d "$1" ]] && [[ -n "$(find "$1" -mindepth 1 -maxdepth 1 -print -quit 2>/dev/null)" ]]
}

# Defense in depth for credential-free modes: refuse to start if infrastructure
# secrets or credential-like environment variables are visible. This does not
# replace the primary boundary (the Orchestrator must not mount secrets).
require_no_infrastructure_credentials() {
  local mode="$1" name
  if dir_has_entries /run/factory/secrets; then
    err "${mode} mode must not receive infrastructure secrets, but /run/factory/secrets is not empty"
    exit "${EXIT_RUNTIME_ENVIRONMENT}"
  fi
  if [[ -n "${SSH_AUTH_SOCK:-}" ]]; then
    err "${mode} mode must not receive an SSH agent socket (SSH_AUTH_SOCK is set)"
    exit "${EXIT_RUNTIME_ENVIRONMENT}"
  fi
  while IFS= read -r name; do
    case "${name}" in
      ANTHROPIC_* | CLAUDE_* | FACTORY_AGENT_*) continue ;;
    esac
    case "${name}" in
      *TOKEN* | *SECRET* | *PASSWORD* | *PASSWD* | *PRIVATE_KEY* | *CREDENTIAL* | *API_KEY* | GIT_ASKPASS | SSH_ASKPASS | \
        GIT_CONFIG_PARAMETERS | GIT_CONFIG_COUNT | GIT_CONFIG_KEY_* | GIT_SSH_COMMAND | GIT_SSH | FACTORY_GIT_CRED_*)
        err "${mode} mode must not receive credential-like environment variables (found: ${name})"
        exit "${EXIT_RUNTIME_ENVIRONMENT}"
        ;;
    esac
  done < <(compgen -e)
}

# Prints the agent settings JSON for the selected sandbox mode.
agent_settings() {
  local mode="$1" extra="${FACTORY_AGENT_ALLOWED_DOMAINS:-}" domains_json='[]' domain
  if [[ -n "${extra}" ]]; then
    local -a domains=()
    IFS=',' read -r -a domains <<<"${extra}"
    for domain in "${domains[@]}"; do
      domain="${domain//[[:space:]]/}"
      [[ -z "${domain}" ]] && continue
      if [[ ! "${domain}" =~ ^(\*\.)?[A-Za-z0-9]([A-Za-z0-9-]{0,62})(\.[A-Za-z0-9]([A-Za-z0-9-]{0,62}))*$ ]]; then
        err "FACTORY_AGENT_ALLOWED_DOMAINS contains an invalid host name: ${domain}"
        exit "${EXIT_INVALID_CONFIG}"
      fi
      domains_json="$(jq -c --arg d "${domain}" '. + [$d]' <<<"${domains_json}")"
    done
  fi
  jq -c --arg mode "${mode}" --argjson extra "${domains_json}" '
    if $mode == "off" then
      # Without the sandbox, Bash commands are not allowed in advance.
      .sandbox = {enabled: false}
      | .permissions.allow -= ["Bash"]
    else
      .sandbox.network.allowedDomains += $extra
      | .sandbox.enableWeakerNestedSandbox = ($mode == "weak")
    end' "${AGENT_SETTINGS_TEMPLATE}"
}

# Verifies that bubblewrap can create the namespaces required by the
# Claude Code sandbox in this container.
check_sandbox() {
  local mode="$1"
  local -a proc_args=(--proc /proc)
  if [[ "${mode}" == "weak" ]]; then
    proc_args=(--bind /proc /proc)
  fi
  if ! /usr/bin/bwrap --ro-bind / / --dev /dev "${proc_args[@]}" --unshare-all --die-with-parent --new-session /bin/true 2>"${TMPDIR:-/tmp}/bwrap-check.$$"; then
    err "the Claude Code sandbox (bubblewrap) cannot start in this container: $(tr '\n' ' ' <"${TMPDIR:-/tmp}/bwrap-check.$$")"
    err "start the agent container with the seccomp profile /opt/factory/security/seccomp-agent-sandbox.json from this image (docker cp it out of a created container; see README.md),"
    err "use FACTORY_AGENT_SANDBOX=weak if /proc cannot be mounted, or FACTORY_AGENT_SANDBOX=off to rely on container isolation only"
    rm -f "${TMPDIR:-/tmp}/bwrap-check.$$"
    exit "${EXIT_SANDBOX_UNAVAILABLE}"
  fi
  rm -f "${TMPDIR:-/tmp}/bwrap-check.$$"
}

# Creates the extra writable sandbox paths below $HOME (tool caches such as
# ~/.cache/go-build or ~/go/pkg/mod). The sandbox can only bind paths that
# exist when a command starts; a missing one would stay read-only.
create_sandbox_write_paths() {
  local settings="$1" path
  while IFS= read -r path; do
    [[ "${path}" == "${HOME}/"* ]] || continue
    mkdir -p -- "${path}"
  done < <(jq -r '.sandbox.filesystem.allowWrite[]?' <<<"${settings}")
}

check_profile_directory() {
  local dir="${CLAUDE_CONFIG_DIR:-/home/agent/.claude}"
  if [[ ! -d "${dir}" || -L "${dir}" || ! -w "${dir}" ]]; then
    err "the Claude profile directory ${dir} must be a writable directory (mount the profile volume there)"
    exit "${EXIT_RUNTIME_ENVIRONMENT}"
  fi
  if ! mountpoint -q "${dir}" 2>/dev/null; then
    info "warning: ${dir} is not a mount point; the Claude profile will not persist after the container is removed"
  fi
}

strip_double_dash() {
  if [[ "${1:-}" == "--" ]]; then
    shift
  fi
  printf '%s\0' "$@"
}

mode_agent() {
  require_non_root
  require_no_infrastructure_credentials agent
  check_profile_directory
  if [[ ! -f /workspace/.factory/context.json ]]; then
    err "the workspace is not prepared (/workspace/.factory/context.json is missing); run prepare first"
    exit "${EXIT_RUNTIME_ENVIRONMENT}"
  fi
  local sandbox="${FACTORY_AGENT_SANDBOX:-strict}"
  case "${sandbox}" in
    strict | weak) check_sandbox "${sandbox}" ;;
    off) info "Claude Code sandbox disabled (FACTORY_AGENT_SANDBOX=off); container isolation is the only boundary" ;;
    *)
      err "FACTORY_AGENT_SANDBOX must be strict, weak or off (got '${sandbox}')"
      exit "${EXIT_INVALID_CONFIG}"
      ;;
  esac
  local settings
  settings="$(agent_settings "${sandbox}")"
  create_sandbox_write_paths "${settings}"
  local -a args=()
  if [[ $# -gt 0 ]]; then
    mapfile -d '' -t args < <(strip_double_dash "$@")
  fi
  cd /workspace
  info "starting Claude Code (agent mode, sandbox ${sandbox})"
  # Fixed infrastructure arguments come first; Orchestrator arguments follow
  # verbatim. Repository-provided settings and MCP configurations are ignored.
  exec "${CLAUDE}" --settings "${settings}" --setting-sources user --strict-mcp-config "${args[@]}"
}

mode_profile() {
  require_non_root
  require_no_infrastructure_credentials profile
  check_profile_directory
  if dir_has_entries /workspace/repositories; then
    err "profile mode must not be started with ticket repositories mounted"
    exit "${EXIT_RUNTIME_ENVIRONMENT}"
  fi
  if [[ ! -t 0 || ! -t 1 ]]; then
    err "profile mode requires an interactive terminal (start the container with a TTY and an attached stdin)"
    exit "${EXIT_RUNTIME_ENVIRONMENT}"
  fi
  local -a args=()
  if [[ $# -gt 0 ]]; then
    mapfile -d '' -t args < <(strip_double_dash "$@")
  fi
  local session_dir="${HOME}/profile-session"
  mkdir -p -- "${session_dir}"
  cd -- "${session_dir}"
  # exec: when Claude Code exits, the container's main process exits as well.
  exec "${CLAUDE}" "${args[@]}"
}

mode_branch_name() {
  local ticket_id="" title=""
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --ticket-id) ticket_id="${2-}"; shift 2 || { usage >&2; exit "${EXIT_USAGE}"; } ;;
      --title) title="${2-}"; shift 2 || { usage >&2; exit "${EXIT_USAGE}"; } ;;
      *) err "unknown argument: $1"; exit "${EXIT_USAGE}" ;;
    esac
  done
  if [[ -z "${ticket_id}" || -z "${title}" ]]; then
    err "usage: branch-name --ticket-id <id> --title <title>"
    exit "${EXIT_USAGE}"
  fi
  exec /usr/bin/python3 -I /opt/factory/lib/factory_config.py branch-name "${ticket_id}" "${title}"
}

main() {
  local mode="${1:-help}"
  if [[ $# -gt 0 ]]; then shift; fi
  case "${mode}" in
    prepare) require_non_root; exec "${BIN}/prepare-workspace.sh" "$@" ;;
    post-job) require_non_root; exec "${BIN}/post-job.sh" "$@" ;;
    agent) mode_agent "$@" ;;
    profile) mode_profile "$@" ;;
    branch-name) mode_branch_name "$@" ;;
    info) exec cat /opt/factory/image-info.json ;;
    help | --help | -h) usage ;;
    *)
      err "unknown mode: ${mode}"
      usage >&2
      exit "${EXIT_USAGE}"
      ;;
  esac
}

main "$@"
