#!/usr/bin/env bash
# Shared helpers for the Software Factory image test suites.
#
# Tests run on a Docker host (Linux CI runner or Docker Desktop) and use only
# named volumes and networks (no bind mounts), so they behave identically on
# Linux, macOS and Windows (Git Bash).
#
# Environment:
#   IMAGE   image under test (default: factory-base-image:dev)

set -o errexit -o nounset -o pipefail
export MSYS_NO_PATHCONV=1 MSYS2_ARG_CONV_EXCL='*'

IMAGE="${IMAGE:-factory-base-image:dev}"
TESTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
REPO_ROOT="$(cd "${TESTS_DIR}/.." && pwd)"
TEST_ID="sft$(date +%s)$$$RANDOM"
TEST_PASSED=0
TEST_FAILED=0
FAILED_NAMES=()
CURRENT_TEST=""
declare -a CLEANUP_VOLUMES=() CLEANUP_CONTAINERS=() CLEANUP_NETWORKS=()

# jq is required on the test host. On Windows, jq.exe must be told not to
# emit CRLF line endings (-b); without a local jq, the image's jq is used.
if command -v jq >/dev/null 2>&1; then
  case "$(uname -s)" in
    MINGW* | MSYS* | CYGWIN*) jq() { command jq -b "$@"; } ;;
  esac
else
  jq() { docker run --rm -i --network none --entrypoint jq "${IMAGE}" "$@"; }
fi

# host_path <path>: converts a POSIX path to a path the Docker CLI accepts.
host_path() {
  if command -v cygpath >/dev/null 2>&1; then cygpath -w "$1"; else printf '%s' "$1"; fi
}

# Hardened runtime options used for every infrastructure container.
RUNTIME_OPTS=(--user 1000:1000 --cap-drop ALL --security-opt no-new-privileges:true --pids-limit 4096)

c_red=$'\033[31m'; c_green=$'\033[32m'; c_reset=$'\033[0m'
if [[ ! -t 1 ]]; then c_red=""; c_green=""; c_reset=""; fi

cleanup_all() {
  local c v n
  local -a found=()
  # Tests run in subshells, so their CLEANUP_* entries do not reach this
  # process; everything named with the TEST_ID prefix is removed as well.
  mapfile -t found < <(docker ps -aq --filter "name=^${TEST_ID}-" 2>/dev/null || true)
  CLEANUP_CONTAINERS+=("${found[@]}")
  mapfile -t found < <(docker volume ls -q --filter "name=^${TEST_ID}-" 2>/dev/null || true)
  CLEANUP_VOLUMES+=("${found[@]}")
  mapfile -t found < <(docker network ls -q --filter "name=^${TEST_ID}-" 2>/dev/null || true)
  CLEANUP_NETWORKS+=("${found[@]}")
  for c in "${CLEANUP_CONTAINERS[@]}"; do docker rm -f "${c}" >/dev/null 2>&1 || true; done
  for v in "${CLEANUP_VOLUMES[@]}"; do docker volume rm -f "${v}" >/dev/null 2>&1 || true; done
  for n in "${CLEANUP_NETWORKS[@]}"; do docker network rm "${n}" >/dev/null 2>&1 || true; done
}
trap cleanup_all EXIT

# ---------------------------------------------------------------------------
# Test structure and assertions
# ---------------------------------------------------------------------------
begin_test() {
  CURRENT_TEST="$1"
  printf -- '--- %s\n' "${CURRENT_TEST}"
}

pass() {
  TEST_PASSED=$((TEST_PASSED + 1))
  printf '%sPASS%s %s\n' "${c_green}" "${c_reset}" "${CURRENT_TEST}"
}

fail() {
  TEST_FAILED=$((TEST_FAILED + 1))
  FAILED_NAMES+=("${CURRENT_TEST}")
  printf '%sFAIL%s %s: %s\n' "${c_red}" "${c_reset}" "${CURRENT_TEST}" "$*"
  return 1
}

# run_test <name> <function>: executes a test function in a subshell so that
# a failing assertion aborts only that test.
run_test() {
  local name="$1" fn="$2" status=0
  begin_test "${name}"
  # errexit is ignored inside a subshell that is part of an || list, so the
  # status is collected with errexit temporarily disabled instead.
  set +o errexit
  (set -o errexit; "${fn}")
  status=$?
  set -o errexit
  if [[ "${status}" -eq 0 ]]; then
    pass
  else
    TEST_FAILED=$((TEST_FAILED + 1))
    FAILED_NAMES+=("${name}")
    printf '%sFAIL%s %s (status %s)\n' "${c_red}" "${c_reset}" "${name}" "${status}"
  fi
}

finish_tests() {
  printf '\n%s: %d passed, %d failed\n' "$(basename "$0")" "${TEST_PASSED}" "${TEST_FAILED}"
  if [[ "${TEST_FAILED}" -gt 0 ]]; then
    printf '  failed: %s\n' "${FAILED_NAMES[@]}"
    exit 1
  fi
}

assert_eq() {
  local expected="$1" actual="$2" message="${3:-values differ}"
  if [[ "${expected}" != "${actual}" ]]; then
    echo "ASSERTION FAILED: ${message}: expected '${expected}', got '${actual}'" >&2
    return 1
  fi
}

assert_ne() {
  local unexpected="$1" actual="$2" message="${3:-values must differ}"
  if [[ "${unexpected}" == "${actual}" ]]; then
    echo "ASSERTION FAILED: ${message}: got '${actual}'" >&2
    return 1
  fi
}

assert_contains() {
  local haystack="$1" needle="$2" message="${3:-missing substring}"
  if [[ "${haystack}" != *"${needle}"* ]]; then
    echo "ASSERTION FAILED: ${message}: '${needle}' not found in: ${haystack:0:2000}" >&2
    return 1
  fi
}

assert_not_contains() {
  local haystack="$1" needle="$2" message="${3:-unexpected substring}"
  if [[ "${haystack}" == *"${needle}"* ]]; then
    echo "ASSERTION FAILED: ${message}: '${needle}' found" >&2
    return 1
  fi
}

# assert_json <json> <jq-filter> <expected> [message]
assert_json() {
  local json="$1" filter="$2" expected="$3" message="${4:-}" actual
  actual="$(jq -r "${filter}" <<<"${json}" 2>/dev/null)" || {
    echo "ASSERTION FAILED: not valid JSON / filter ${filter} failed: ${json:0:2000}" >&2
    return 1
  }
  assert_eq "${expected}" "${actual}" "${message:-${filter}}"
}

# ---------------------------------------------------------------------------
# Docker helpers
# ---------------------------------------------------------------------------
new_volume() {
  local name="${TEST_ID}-$1"
  docker volume create "${name}" >/dev/null
  CLEANUP_VOLUMES+=("${name}")
  printf '%s' "${name}"
}

new_network() {
  local name="${TEST_ID}-net-${RANDOM}${RANDOM}"
  docker network create "${name}" >/dev/null
  CLEANUP_NETWORKS+=("${name}")
  printf '%s' "${name}"
}

# Volumes are initialized by mounting them over /artifacts, an agent-owned
# directory in the image, so that the volume root is owned by 1000:1000.

# vol_write <volume> <relative-path> [mode] < content
vol_write() {
  local volume="$1" path="$2" mode="${3:-0644}"
  docker run --rm -i --user 1000:1000 --network none -v "${volume}:/artifacts" --entrypoint bash "${IMAGE}" \
    -c 'set -e; mkdir -p "$(dirname "/artifacts/$1")"; cat > "/artifacts/$1"; chmod "$2" "/artifacts/$1"' _ "${path}" "${mode}"
}

# vol_exec <volume> <script> [args...]: runs a bash script with the volume at /artifacts.
vol_exec() {
  local volume="$1" script="$2"
  shift 2
  docker run --rm -i --user 1000:1000 --network none -v "${volume}:/artifacts" --entrypoint bash "${IMAGE}" -c "${script}" _ "$@"
}

# vol_read <volume> <relative-path>
vol_read() {
  vol_exec "$1" 'cat "/artifacts/$1"' "$2"
}

# vol_init <volume>: forces initialization (ownership) of an empty volume.
vol_init() {
  vol_exec "$1" 'true'
}

# tar_into_volume <volume> <host-directory>
tar_into_volume() {
  local volume="$1" dir="$2"
  tar -C "${dir}" -cf - . | docker run --rm -i --user 1000:1000 --network none -v "${volume}:/artifacts" \
    --entrypoint tar "${IMAGE}" -xf - -C /artifacts
}

# ---------------------------------------------------------------------------
# Git test server
# ---------------------------------------------------------------------------
GIT_SERVER=""
GIT_NETWORK=""
GIT_SERVER_HOST="git.test"
GIT_BASE_URL="https://git.test:8443"

start_git_server() {
  GIT_NETWORK="$(new_network)"
  local fixtures
  fixtures="$(new_volume "fixtures-${RANDOM}${RANDOM}")"
  tar_into_volume "${fixtures}" "${TESTS_DIR}/fixtures/git-server"
  GIT_SERVER="${TEST_ID}-gitserver-${RANDOM}${RANDOM}"
  docker run -d --name "${GIT_SERVER}" --network "${GIT_NETWORK}" --network-alias "${GIT_SERVER_HOST}" \
    "${RUNTIME_OPTS[@]}" -v "${fixtures}:/fixtures:ro" --entrypoint bash "${IMAGE}" \
    -c 'bash /fixtures/admin.sh init && exec bash /fixtures/admin.sh serve' >/dev/null
  CLEANUP_CONTAINERS+=("${GIT_SERVER}")
  local i
  for i in $(seq 1 50); do
    if grep -q 'listening' <<<"$(docker logs "${GIT_SERVER}" 2>&1)"; then
      return 0
    fi
    sleep 0.2
  done
  docker logs "${GIT_SERVER}" >&2 || true
  echo "git test server did not start" >&2
  return 1
}

git_admin() {
  docker exec "${GIT_SERVER}" bash /fixtures/admin.sh "$@"
}

# ---------------------------------------------------------------------------
# Phase runners. Each returns the container's exit code in LAST_EXIT and its
# stdout (the JSON result) in LAST_OUTPUT; stderr goes to LAST_STDERR.
# ---------------------------------------------------------------------------
LAST_EXIT=0
LAST_OUTPUT=""
LAST_STDERR=""

# run_container <docker-run-args...> -- <image-args...>
run_container() {
  local -a docker_args=()
  while [[ $# -gt 0 && "$1" != "--" ]]; do docker_args+=("$1"); shift; done
  shift
  local errfile
  errfile="$(mktemp)"
  LAST_EXIT=0
  LAST_OUTPUT="$(docker run --rm "${RUNTIME_OPTS[@]}" "${docker_args[@]}" "${IMAGE}" "$@" 2>"${errfile}")" || LAST_EXIT=$?
  LAST_STDERR="$(cat "${errfile}")"
  rm -f "${errfile}"
  if [[ -n "${VERBOSE:-}" ]]; then
    printf '%s\n' "${LAST_STDERR}" >&2
  fi
}

show_last() {
  echo "exit=${LAST_EXIT}" >&2
  echo "stdout=${LAST_OUTPUT}" >&2
  echo "stderr=${LAST_STDERR}" >&2
}
