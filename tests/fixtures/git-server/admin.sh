#!/usr/bin/env bash
# Administration helper for the HTTPS Git test server (tests only).
# Runs inside the server container: docker exec <server> bash /fixtures/admin.sh <command> ...
set -euo pipefail
SRV=/home/agent/srv
ROOT="${SRV}/git"
CONFIG="${SRV}/repos.json"
export HOME=/home/agent GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null
G=(git -c init.defaultBranch=main -c user.name=Upstream -c user.email=upstream@example.com -c core.hooksPath=/dev/null)

cmd="$1"; shift
case "${cmd}" in
  init)
    mkdir -p "${ROOT}"
    echo '{"repos": {}}' > "${CONFIG}"
    : > "${SRV}/access.log"
    openssl req -x509 -newkey rsa:2048 -nodes -days 2 -subj "/CN=git.test" \
      -addext "subjectAltName=DNS:git.test" -keyout "${SRV}/key.pem" -out "${SRV}/cert.pem" 2>/dev/null
    ;;
  serve)
    exec python3 /fixtures/server.py --root "${ROOT}" --config "${CONFIG}" --cert "${SRV}/cert.pem" \
      --key "${SRV}/key.pem" --log "${SRV}/access.log" --port 8443 --http-port 8080
    ;;
  cert) cat "${SRV}/cert.pem" ;;
  log) cat "${SRV}/access.log" ;;
  create-repo)
    # create-repo <key> <username> <token> <public> <base-branch> [existing-ticket-branch]
    key="$1" user="$2" token="$3" public="$4" base="$5" extra="${6:-}"
    repo="${ROOT}/${key}"
    "${G[@]}" init --quiet --bare "${repo}"
    "${G[@]}" -C "${repo}" config http.receivepack true
    "${G[@]}" -C "${repo}" config receive.denyNonFastForwards true
    "${G[@]}" -C "${repo}" config receive.denyDeletes true
    "${G[@]}" -C "${repo}" symbolic-ref HEAD "refs/heads/${base}"
    work="$(mktemp -d)"
    "${G[@]}" init --quiet -b "${base}" "${work}"
    printf '# %s\n' "${key}" > "${work}/README.md"
    printf '*.log\nbuild/\n' > "${work}/.gitignore"
    mkdir -p "${work}/src"
    printf 'hello\n' > "${work}/src/app.txt"
    printf 'to be deleted\n' > "${work}/obsolete.txt"
    "${G[@]}" -C "${work}" add -A
    "${G[@]}" -C "${work}" commit --quiet -m "initial commit"
    "${G[@]}" -C "${work}" push --quiet "${repo}" "HEAD:refs/heads/${base}"
    if [[ -n "${extra}" ]]; then
      "${G[@]}" -C "${work}" checkout --quiet -b "${extra}"
      printf 'previous work\n' > "${work}/src/previous.txt"
      "${G[@]}" -C "${work}" add -A
      "${G[@]}" -C "${work}" commit --quiet -m "previous run work"
      "${G[@]}" -C "${work}" push --quiet "${repo}" "HEAD:refs/heads/${extra}"
    fi
    rm -rf "${work}"
    tmp="$(mktemp)"
    jq --arg k "${key}" --arg u "${user}" --arg t "${token}" --argjson p "${public}" \
      '.repos[$k] = {username: $u, token: $t, public: $p}' "${CONFIG}" > "${tmp}" && mv "${tmp}" "${CONFIG}"
    ;;
  head)
    # head <key> <branch>: prints the branch head or nothing
    git -C "${ROOT}/$1" rev-parse --verify --quiet "refs/heads/$2^{commit}" || true
    ;;
  branches) git -C "${ROOT}/$1" for-each-ref --format='%(refname:short)' refs/heads ;;
  file-at)
    # file-at <key> <branch> <path>
    git -C "${ROOT}/$1" show "refs/heads/$2:$3"
    ;;
  ls-tree) git -C "${ROOT}/$1" ls-tree -r --name-only "refs/heads/$2" ;;
  log-subjects) git -C "${ROOT}/$1" log --format=%s "refs/heads/$2" ;;
  advance)
    # advance <key> <branch> <message>: simulates a concurrent upstream commit
    key="$1" branch="$2" msg="$3"
    work="$(mktemp -d)"
    "${G[@]}" clone --quiet --branch "${branch}" "${ROOT}/${key}" "${work}"
    printf '%s\n' "${msg}" >> "${work}/upstream.txt"
    "${G[@]}" -C "${work}" add -A
    "${G[@]}" -C "${work}" commit --quiet -m "${msg}"
    "${G[@]}" -C "${work}" push --quiet origin "HEAD:refs/heads/${branch}"
    rm -rf "${work}"
    ;;
  reject-pushes)
    printf '#!/bin/sh\necho "push rejected by test policy" >&2\nexit 1\n' > "${ROOT}/$1/hooks/pre-receive"
    chmod +x "${ROOT}/$1/hooks/pre-receive"
    ;;
  *) echo "unknown command ${cmd}" >&2; exit 2 ;;
esac
