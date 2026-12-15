#!/usr/bin/env bash
# allocate-version.sh --commit <sha> --run-id <id> [--remote origin] [--max-attempts 10]
#
# Allocates the next semantic version tag (vMAJOR.MINOR.PATCH) for a commit
# and pushes it to the remote. Prints the version on stdout and, when
# running in GitHub Actions, writes "version=<tag>" and "reused=<bool>" to
# $GITHUB_OUTPUT.
#
# Rules:
#   * Only tags matching ^v(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$
#     are considered; everything else is ignored.
#   * The highest version is determined numerically (never lexicographically);
#     the patch component is incremented by one; major and minor are kept.
#     Without any valid tag the first version is v0.0.1.
#   * Idempotency: if the commit already carries a valid version tag (for
#     example from an earlier attempt of the same workflow run), that tag is
#     reused and no new version is allocated. One commit never receives two
#     versions.
#   * Conflict safety: tags are created atomically on the remote (a plain,
#     non-forced tag push fails if the tag already exists). On conflict the
#     tags are re-fetched and allocation is retried with bounded attempts.
#     Existing tags are never overwritten, moved or deleted remotely.
#   * The annotated tag message records the commit and the workflow run that
#     allocated it.
set -o errexit -o nounset -o pipefail

commit=""
run_id=""
remote="origin"
max_attempts=10

while [[ $# -gt 0 ]]; do
  case "$1" in
    --commit) commit="$2"; shift 2 ;;
    --run-id) run_id="$2"; shift 2 ;;
    --remote) remote="$2"; shift 2 ;;
    --max-attempts) max_attempts="$2"; shift 2 ;;
    *) echo "unknown argument: $1" >&2; exit 2 ;;
  esac
done
if [[ ! "${commit}" =~ ^[0-9a-f]{40}([0-9a-f]{24})?$ || -z "${run_id}" ]]; then
  echo "usage: allocate-version.sh --commit <full-sha> --run-id <id> [--remote <name>] [--max-attempts <n>]" >&2
  exit 2
fi

readonly SEMVER_RE='^v(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$'

log() { echo "allocate-version: $*" >&2; }

fetch_tags() {
  # --force updates local tags that differ from the remote; remote tags are
  # the source of truth. Local-only tags are pruned.
  git fetch --quiet --force --prune --prune-tags --no-recurse-submodules "${remote}" '+refs/tags/*:refs/tags/*'
}

# Prints valid version tags as "MAJOR MINOR PATCH TAG", one per line.
valid_versions() {
  local tag
  while IFS= read -r tag; do
    if [[ "${tag}" =~ ${SEMVER_RE} ]]; then
      printf '%s %s %s %s\n' "${BASH_REMATCH[1]}" "${BASH_REMATCH[2]}" "${BASH_REMATCH[3]}" "${tag}"
    fi
  done < <("$@")
}

highest_version() {
  valid_versions git tag --list 'v*' | sort -k1,1n -k2,2n -k3,3n | tail -n 1
}

# Prints the highest valid version tag pointing at the commit, if any.
existing_version_for_commit() {
  valid_versions git tag --points-at "${commit}" | sort -k1,1n -k2,2n -k3,3n | tail -n 1 | awk '{print $4}'
}

next_version() {
  local highest
  highest="$(highest_version)"
  if [[ -z "${highest}" ]]; then
    echo "v0.0.1"
  else
    local major minor patch
    read -r major minor patch _ <<<"${highest}"
    echo "v${major}.${minor}.$((patch + 1))"
  fi
}

emit() {
  local version="$1" reused="$2"
  if [[ -n "${GITHUB_OUTPUT:-}" ]]; then
    {
      echo "version=${version}"
      echo "reused=${reused}"
    } >>"${GITHUB_OUTPUT}"
  fi
  echo "${version}"
}

git cat-file -e "${commit}^{commit}" || {
  log "commit ${commit} is not available locally"
  exit 1
}

for ((attempt = 1; attempt <= max_attempts; attempt++)); do
  fetch_tags
  existing="$(existing_version_for_commit)"
  if [[ -n "${existing}" ]]; then
    allocated_by="$(git tag --list --format='%(contents)' "${existing}" | sed -n 's/^workflow-run-id: //p' | head -n 1)"
    if [[ "${allocated_by}" == "${run_id}" ]]; then
      log "commit already tagged ${existing} by this workflow run; reusing it"
    else
      log "commit already tagged ${existing} (allocated by run '${allocated_by:-unknown}'); reusing it"
    fi
    emit "${existing}" true
    exit 0
  fi

  candidate="$(next_version)"
  log "attempt ${attempt}/${max_attempts}: allocating ${candidate} for ${commit}"
  git -c user.name="github-actions[bot]" -c user.email="41898282+github-actions[bot]@users.noreply.github.com" \
    tag --annotate --no-sign "${candidate}" "${commit}" \
    -m "Release ${candidate}" -m "commit: ${commit}" -m "workflow-run-id: ${run_id}"
  if git push --quiet --no-verify "${remote}" "refs/tags/${candidate}:refs/tags/${candidate}"; then
    log "allocated ${candidate}"
    emit "${candidate}" false
    exit 0
  fi
  log "tag ${candidate} was claimed concurrently; retrying"
  git tag --delete "${candidate}" >/dev/null
  sleep "$((RANDOM % 3 + attempt))"
done

log "could not allocate a version after ${max_attempts} attempts"
exit 1
