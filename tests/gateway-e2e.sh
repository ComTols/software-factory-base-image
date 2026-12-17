#!/usr/bin/env bash
# prepare -> agent commit -> export -> publish against a real git-gateway
# (development Compose setup, mock provider, plain HTTP, allowInsecureHttp).
# Not part of CI: it needs the git-gateway repository next to this one.
#
# Usage: GIT_GATEWAY_DIR=../git-gateway IMAGE=factory-base-image:dev bash tests/gateway-e2e.sh
#
# The gateway runs as its own Compose project (no host ports, fresh database)
# that is removed afterwards. A Git version change that adds a push capability
# the gateway rejects (push options, signed/atomic pushes, tags, shallow) makes
# the publish step fail.
# shellcheck source=lib/testlib.sh
source "$(dirname "$0")/lib/testlib.sh"

GIT_GATEWAY_DIR="$(cd "${GIT_GATEWAY_DIR:-${REPO_ROOT}/../git-gateway}" && pwd)"
GG_PROJECT="${TEST_ID}-gg"
GG_NET="${GG_PROJECT}_default"
GG_OVERRIDE="$(mktemp)"
cat >"${GG_OVERRIDE}" <<'EOF'
services:
  postgres:
    ports: !reset []
  gateway:
    ports: !reset []
    environment:
      GG_GIT_PUBLIC_BASE_URL: http://gateway:8081/git
EOF
GG_ENCRYPTION_KEY="$(openssl rand -base64 32)"
export GG_ENCRYPTION_KEY
gg_compose() {
  docker compose -p "${GG_PROJECT}" -f "$(host_path "${GIT_GATEWAY_DIR}/docker-compose.yml")" -f "$(host_path "${GG_OVERRIDE}")" "$@"
}
gg_down() { gg_compose down -v --remove-orphans >/dev/null 2>&1 || true; rm -f "${GG_OVERRIDE}"; cleanup_all; }
trap gg_down EXIT

# gg_api <method> <path> [json]: management API (mock auth) from inside the Compose network.
gg_api() {
  docker run --rm --network "${GG_NET}" --entrypoint curl "${IMAGE}" -sS -f -X "$1" \
    -H 'Authorization: Bearer orchestrator-dev-token' -H 'Content-Type: application/json' \
    "http://gateway:8080$2" ${3:+-d "$3"}
}

test_gateway_flow() {
  gg_compose up -d --build --wait >/dev/null
  local i
  for i in $(seq 1 30); do
    gg_api GET /api/v1/providers >/dev/null 2>&1 && break
    [[ "${i}" -lt 30 ]] || { gg_compose logs gateway >&2; return 1; }
    sleep 1
  done
  local provider repo_id uuid branch issued url token
  provider="$(gg_api POST /api/v1/providers '{"name":"mock-a","type":"mock","baseUrl":"http://mock-upstream:9000"}' | jq -r .id)"
  gg_api POST /api/v1/credentials \
    "{\"providerId\":\"${provider}\",\"scope\":\"provider\",\"name\":\"bot\",\"secret\":\"mock-token-provider-a\"}" >/dev/null
  repo_id="$(gg_api POST /api/v1/repositories \
    "{\"providerId\":\"${provider}\",\"userId\":\"customer-acme\",\"remoteUrl\":\"http://mock-upstream:9000/acme/webapp.git\"}" | jq -r .id)"
  uuid="$(docker run --rm --network none --entrypoint cat "${IMAGE}" /proc/sys/kernel/random/uuid | tr -d '\r')"
  branch="isalian/SF-1/${uuid}"
  issued="$(gg_api POST /api/v1/run-authorizations \
    "{\"runId\":\"${uuid}\",\"repositoryId\":\"${repo_id}\",\"branch\":\"${branch}\",\"targetBranch\":\"main\"}")"
  url="$(jq -r .authorization.repositoryUrl <<<"${issued}")"
  token="$(jq -r .token <<<"${issued}")"
  assert_contains "${url}" "http://gateway:8081/git/"

  local ws cfg sec art
  ws="$(new_volume ws)"; cfg="$(new_volume cfg)"; sec="$(new_volume sec)"; art="$(new_volume art)"
  for v in "${ws}" "${art}"; do vol_init "${v}"; done
  printf '%s\n' "${token}" | vol_write "${sec}" repo-1-token 0400
  local repo
  repo="$(jq -cn --arg u "${url}" '{id: "repo-1", name: "webapp", url: $u, allowInsecureHttp: true,
    authentication: {type: "https_token", username: "run", secretFile: "/run/factory/secrets/repo-1-token"}}')"
  jq -n --arg b "${branch}" --argjson r "${repo}" '{schemaVersion: 1, runId: "gg-e2e",
    git: {authorName: "Agent", authorEmail: "agent@example.com"},
    ticket: {id: "SF-1", title: "Gateway E2E", branch: $b}, repositories: [$r + {baseBranch: "main"}]}' |
    vol_write "${cfg}" job.json

  run_container --network "${GG_NET}" -v "${ws}:/workspace" -v "${cfg}:/run/factory/config:ro" \
    -v "${sec}:/run/factory/secrets:ro" -- prepare --config /run/factory/config/job.json
  [[ "${LAST_EXIT}" -eq 0 ]] || { show_last; return 1; }
  local prep="${LAST_OUTPUT}"
  assert_json "${prep}" '.branch' "${branch}"
  assert_not_contains "${prep}${LAST_STDERR}" "${token}" "run token in prepare output"

  docker run --rm -i "${RUNTIME_OPTS[@]}" --network none -v "${ws}:/workspace" --entrypoint bash "${IMAGE}" -s <<'EOF'
set -euo pipefail
cd /workspace/repositories/webapp
echo 'print("from the agent")' > agent.py && git add -A && git commit -qm "feat(SF-1): add agent.py"
EOF
  jq -n --argjson p "${prep}" '{schemaVersion: 1, runId: "gg-e2e", ticketId: "SF-1", phase: "export", branch: $p.branch,
    git: {authorName: "Agent", authorEmail: "agent@example.com"},
    repositories: [$p.repositories[] | {id, name, expectedInitialCommit: .initialCommit}]}' | vol_write "${cfg}" export.json
  run_container --network none -v "${ws}:/workspace" -v "${cfg}:/run/factory/config:ro" -v "${art}:/artifacts" \
    -- post-job --config /run/factory/config/export.json
  [[ "${LAST_EXIT}" -eq 0 ]] || { show_last; return 1; }
  local exp="${LAST_OUTPUT}" final
  final="$(jq -r '.repositories[0].finalCommit' <<<"${exp}")"

  jq -n --argjson p "${prep}" --argjson r "${repo}" --arg final "${final}" '{schemaVersion: 1, runId: "gg-e2e",
    ticketId: "SF-1", phase: "publish", branch: $p.branch,
    repositories: [$r + {expectedInitialCommit: $p.repositories[0].initialCommit, expectedFinalCommit: $final}]}' |
    vol_write "${cfg}" publish.json
  local status
  for status in published already_published; do
    run_container --network "${GG_NET}" -v "${art}:/artifacts:ro" -v "${cfg}:/run/factory/config:ro" \
      -v "${sec}:/run/factory/secrets:ro" -- post-job --config /run/factory/config/publish.json
    [[ "${LAST_EXIT}" -eq 0 ]] || { show_last; return 1; }
    assert_json "${LAST_OUTPUT}" '.repositories[0].status' "${status}"
    assert_json "${LAST_OUTPUT}" '.repositories[0].remoteCommitAfter' "${final}"
  done

  # The commit arrived at the provider (mock upstream), not only at the gateway.
  local upstream
  upstream="$(docker run --rm --network "${GG_NET}" --entrypoint git "${IMAGE}" -c credential.helper= ls-remote \
    "http://x:mock-token-provider-a@mock-upstream:9000/acme/webapp.git" "refs/heads/${branch}")"
  assert_contains "${upstream}" "${final}"
}

run_test "git-gateway (mock provider, plain HTTP): prepare -> export -> publish" test_gateway_flow
finish_tests
