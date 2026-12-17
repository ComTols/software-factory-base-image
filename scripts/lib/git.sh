#!/usr/bin/env bash
# Git helpers for credential-bearing and credential-free infrastructure phases.
#
# Security model:
#   * Every Git process runs with a cleared environment (env -i), a private
#     HOME, no system configuration and a root-owned global configuration
#     (/opt/factory/lib/gitconfig-trusted). Inherited variables such as
#     GIT_DIR, GIT_CONFIG_PARAMETERS, GIT_SSH_COMMAND or SSH_AUTH_SOCK cannot
#     influence the operation.
#   * Credentials are never placed in URLs, Git configuration files, command
#     line arguments or environment variables. HTTPS tokens are delivered by
#     the static credential helper git-credential-factory, which reads the
#     token from the secret file at request time and only answers requests
#     for the exact protocol, host and repository path of the configured
#     remote. SSH keys are used via a strict, non-interactive ssh command with
#     a dedicated known_hosts file.
#   * Authentication options are passed with `git -c`, which is not persisted
#     into the repository configuration.

# shellcheck source=common.sh
# shellcheck disable=SC2034  # arrays are consumed by the sourcing scripts

readonly GIT_TRUSTED_CONFIG="${FACTORY_LIB}/gitconfig-trusted"
readonly GIT_CREDENTIAL_HELPER="${FACTORY_LIB}/git-credential-factory"

# Base environment for all Git invocations (populated by git_env_init).
GIT_BASE_ENV=()
# Per-repository authentication (populated by git_auth_setup).
GIT_AUTH_ENV=()
GIT_AUTH_ARGS=()
# Per-repository transport exceptions, applied after GIT_PROTOCOL_ARGS
# (populated by git_auth_setup; only the allowInsecureHttp opt-in).
GIT_TRANSPORT_ARGS=()
# Network protocol restrictions for remote operations. Plain HTTP stays
# disabled unless a repository sets allowInsecureHttp.
readonly GIT_PROTOCOL_ARGS=(
  -c protocol.allow=never
  -c protocol.https.allow=always
  -c protocol.ssh.allow=always
  -c protocol.http.allow=never
  -c http.followRedirects=initial
)

git_env_init() {
  local home="${FACTORY_TMP}/git-home"
  mkdir -p "${home}"
  GIT_BASE_ENV=(
    "PATH=/usr/bin:/bin"
    "HOME=${home}"
    "XDG_CONFIG_HOME=${home}/.config"
    "LANG=C.UTF-8"
    "LC_ALL=C.UTF-8"
    "TMPDIR=${FACTORY_TMP}"
    "GIT_CONFIG_NOSYSTEM=1"
    "GIT_CONFIG_GLOBAL=${GIT_TRUSTED_CONFIG}"
    "GIT_TERMINAL_PROMPT=0"
    "GCM_INTERACTIVE=never"
    "GIT_LFS_SKIP_PUSH=1"
  )
}

# git_auth_reset: no credentials (used for unauthenticated remotes and all
# local operations).
git_auth_reset() {
  GIT_AUTH_ENV=()
  GIT_AUTH_ARGS=(-c credential.helper= -c core.askPass= -c core.sshCommand=)
  GIT_TRANSPORT_ARGS=()
}

# repo_allows_insecure_http <repository-json>: true if the (validated)
# repository opted in to a plain-HTTP remote.
repo_allows_insecure_http() {
  [[ "$(jq -r '.allowInsecureHttp == true and .remote.protocol == "http"' <<<"$1")" == "true" ]]
}

# git_auth_setup <repository-json>
# Prepares authentication for exactly one remote. Returns non-zero with a
# message on stdout when the credential material is unusable.
git_auth_setup() {
  local repo="$1" auth_type
  git_auth_reset
  auth_type="$(jq -r '.authentication.type' <<<"${repo}")"
  local ca_file
  local -a tls_args=()
  ca_file="$(jq -r '.tlsCaFile // empty' <<<"${repo}")"
  if [[ -n "${ca_file}" ]]; then
    if [[ ! -f "${ca_file}" || -L "${ca_file}" || ! -r "${ca_file}" ]]; then
      echo "tlsCaFile is not a readable regular file: ${ca_file}"
      return 1
    fi
    tls_args=(-c "http.sslCAInfo=${ca_file}" -c http.sslCAPath=)
  fi
  case "${auth_type}" in
    none)
      ;;
    https_token)
      local secret_file message
      secret_file="$(jq -r '.authentication.secretFile' <<<"${repo}")"
      if ! message="$(check_secret_file "${secret_file}")"; then
        echo "${message}"
        return 1
      fi
      GIT_AUTH_ARGS=(-c credential.helper= -c "credential.helper=${GIT_CREDENTIAL_HELPER}" -c credential.useHttpPath=true
        -c core.askPass= -c core.sshCommand=)
      GIT_AUTH_ENV=(
        "FACTORY_GIT_CRED_PROTOCOL=$(jq -r '.remote.protocol' <<<"${repo}")"
        "FACTORY_GIT_CRED_HOST=$(jq -r '.remote.credentialHost' <<<"${repo}")"
        "FACTORY_GIT_CRED_PATH=$(jq -r '.remote.path' <<<"${repo}")"
        "FACTORY_GIT_CRED_USERNAME=$(jq -r '.authentication.username' <<<"${repo}")"
        "FACTORY_GIT_CRED_SECRET_FILE=${secret_file}"
      )
      ;;
    ssh)
      local key_file known_hosts ssh_dir
      key_file="$(jq -r '.authentication.privateKeyFile' <<<"${repo}")"
      known_hosts="$(jq -r '.authentication.knownHostsFile' <<<"${repo}")"
      for file in "${key_file}" "${known_hosts}"; do
        if [[ ! -f "${file}" || -L "${file}" || ! -r "${file}" ]]; then
          echo "SSH credential file is not a readable regular file: ${file}"
          return 1
        fi
      done
      # OpenSSH requires private keys to be inaccessible to other users; the
      # mounted file may have broader permissions, so a private copy is used
      # and removed together with the temporary directory.
      ssh_dir="$(mktemp -d "${FACTORY_TMP}/ssh.XXXXXXXX")"
      chmod 0700 "${ssh_dir}"
      install -m 0600 /dev/null "${ssh_dir}/key"
      cat -- "${key_file}" >>"${ssh_dir}/key"
      install -m 0600 /dev/null "${ssh_dir}/known_hosts"
      cat -- "${known_hosts}" >>"${ssh_dir}/known_hosts"
      # All interpolated paths consist of [A-Za-z0-9._/-] only (mktemp under
      # FACTORY_TMP), so the command string is safe for Git's shell parsing.
      GIT_AUTH_ARGS=(-c credential.helper= -c core.askPass=
        -c "core.sshCommand=/usr/bin/ssh -F /dev/null -i ${ssh_dir}/key -o IdentitiesOnly=yes -o IdentityAgent=none -o UserKnownHostsFile=${ssh_dir}/known_hosts -o GlobalKnownHostsFile=/dev/null -o StrictHostKeyChecking=yes -o UpdateHostKeys=no -o BatchMode=yes -o PasswordAuthentication=no -o KbdInteractiveAuthentication=no -o ConnectTimeout=30")
      ;;
    *)
      echo "unsupported authentication type: ${auth_type}"
      return 1
      ;;
  esac
  GIT_AUTH_ARGS+=("${tls_args[@]}")
  if repo_allows_insecure_http "${repo}"; then
    GIT_TRANSPORT_ARGS=(-c protocol.http.allow=always)
  fi
}

# git_run <git-args...>: local Git command without credentials. Output goes
# to the caller's stdout (which is stderr unless captured).
git_run() {
  env -i "${GIT_BASE_ENV[@]}" /usr/bin/git -c credential.helper= -c core.askPass= -c core.sshCommand= -c core.hooksPath=/dev/null "$@"
}

# git_remote <stderr-file> <git-args...>: Git command with the current
# repository authentication. stderr is stored in the given file (for error
# classification) and then copied to the script's stderr.
git_remote() {
  local errfile="$1"
  shift
  local status=0
  env -i "${GIT_BASE_ENV[@]}" "${GIT_AUTH_ENV[@]}" /usr/bin/git "${GIT_AUTH_ARGS[@]}" "${GIT_PROTOCOL_ARGS[@]}" \
    "${GIT_TRANSPORT_ARGS[@]}" -c core.hooksPath=/dev/null "$@" 2>|"${errfile}" || status=$?
  cat -- "${errfile}" >&2 || true
  return "${status}"
}

# classify_git_failure <stderr-file>: prints "auth" or "transport".
classify_git_failure() {
  local errfile="$1"
  if grep -Eqi 'authentication failed|could not read (username|password)|terminal prompts disabled|returned error: (401|403)|permission denied \(publickey|host key verification failed|invalid username or password|access denied|HTTP Basic: Access denied' -- "${errfile}" 2>/dev/null; then
    echo auth
  else
    echo transport
  fi
}

# secret_pattern_files <config-json>: writes one grep pattern file per
# configured HTTPS token into FACTORY_TMP and prints their paths. Used to
# assert that no token was persisted anywhere.
secret_pattern_files() {
  local config="$1" index=0 file
  while IFS= read -r file; do
    [[ -n "${file}" && -f "${file}" ]] || continue
    local pattern="${FACTORY_TMP}/secret-pattern.${index}"
    head -n 1 -- "${file}" | tr -d '\r\n' >"${pattern}"
    if [[ -s "${pattern}" ]]; then
      printf '%s\n' "${pattern}"
    fi
    index=$((index + 1))
  done < <(jq -r '.repositories[].authentication | select(.type == "https_token") | .secretFile' <<<"${config}")
}

# path_contains_secret <path> <pattern-file...>: returns 0 if any pattern
# occurs in a non-object file below path.
path_contains_secret() {
  local path="$1"
  shift
  local pattern
  for pattern in "$@"; do
    if grep -rqIF --exclude-dir=objects --exclude-dir=lfs -f "${pattern}" -- "${path}" 2>/dev/null; then
      return 0
    fi
  done
  return 1
}
