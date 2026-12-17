#!/usr/bin/env bash
# Minimal smoke test for the image. Requires Docker and jq (falls back to the
# image's jq). Usage: IMAGE=factory-base-image:dev bash tests/smoke-test.sh
# With CLAUDE_PROFILE_VOLUME=<logged-in profile volume>, a real headless agent
# run in the strict sandbox is tested as well (uses the profile's Claude quota).
# shellcheck source=lib/testlib.sh
source "$(dirname "$0")/lib/testlib.sh"

test_toolchains() {
  docker run --rm -i --network none --entrypoint bash "${IMAGE}" -s <<'EOF'
set -euo pipefail
for t in git git-lfs gcc g++ clang make cmake ninja gdb jq yq rg fd shellcheck shfmt protoc \
         go gopls golangci-lint gofumpt goimports staticcheck dlv govulncheck mockgen gotests ogen \
         oapi-codegen sqlc air protoc-gen-go protoc-gen-go-grpc node npm pnpm yarn tsc ng eslint prettier \
         python3 pipx uv pytest ruff mypy black rustc cargo java mvn claude bwrap; do
  command -v "$t" >/dev/null || { echo "missing tool: $t" >&2; exit 1; }
done
claude --version
test "$(id -u):$(id -g)" = "1000:1000"
! command -v sudo
! touch /opt/factory/bin/entrypoint.sh 2>/dev/null
! touch /etc/claude-code/managed-settings.json 2>/dev/null
! touch /usr/local/bin/x 2>/dev/null
cd "$(mktemp -d)"
printf 'package main\nimport "fmt"\nfunc main() { fmt.Println("ok") }\n' > main.go
go mod init smoke >/dev/null 2>&1
test "$(go run .)" = ok
for target in linux/amd64 linux/arm64 windows/amd64 windows/arm64; do
  GOOS="${target%/*}" GOARCH="${target#*/}" CGO_ENABLED=0 go build -o "out-${target/\//-}" .
done
file out-linux-arm64 | grep -q aarch64
file out-windows-amd64 | grep -q 'PE32+'
CGO_ENABLED=1 CC=aarch64-linux-gnu-gcc GOOS=linux GOARCH=arm64 go build -o cgo-arm64 .
CGO_ENABLED=1 CC=x86_64-w64-mingw32-gcc GOOS=windows GOARCH=amd64 go build -o cgo-win.exe .
node -e 'console.log(1)' >/dev/null
python3 -c 'print(1)' >/dev/null
printf 'fn main(){println!("ok");}\n' > m.rs && rustc -o m m.rs && test "$(./m)" = ok
printf 'class H{public static void main(String[] a){System.out.println("ok");}}\n' > H.java && test "$(java H.java)" = ok
EOF
}

test_end_to_end() {
  start_git_server
  local tok_a="sftest-backend-${RANDOM}${RANDOM}" tok_b="sftest-frontend-${RANDOM}${RANDOM}"
  git_admin create-repo team/backend.git oauth2 "${tok_a}" false master >/dev/null
  git_admin create-repo team/frontend.git oauth2 "${tok_b}" false main >/dev/null
  local ca ws cfg sec art prof cfg2 sec2
  ca="$(git_admin cert)"
  ws="$(new_volume ws)"; cfg="$(new_volume cfg)"; sec="$(new_volume sec)"; art="$(new_volume art)"
  prof="$(new_volume prof)"; cfg2="$(new_volume cfg2)"; sec2="$(new_volume sec2)"
  for v in "${ws}" "${art}" "${prof}"; do vol_init "${v}"; done
  printf '%s\n' "${ca}" | vol_write "${cfg}" ca.pem
  printf '%s\n' "${ca}" | vol_write "${cfg2}" ca.pem
  printf '# SF-42\n\nOriginal requirements.\n' | vol_write "${cfg}" ticket.md
  printf '%s\n' "${tok_a}" | vol_write "${sec}" backend-token 0400
  printf '%s\n' "${tok_b}" | vol_write "${sec}" frontend-token 0400
  printf '%s\n' "${tok_a}" | vol_write "${sec2}" backend-token 0400
  printf '%s\n' "${tok_b}" | vol_write "${sec2}" frontend-token 0400

  repo_json() { # name base token-file
    jq -cn --arg n "$1" --arg b "$2" --arg s "/run/factory/secrets/$3" --arg u "${GIT_BASE_URL}/team/$1.git" \
      '{id: ($n + "-repo"), name: $n, url: $u, baseBranch: $b, tlsCaFile: "/run/factory/config/ca.pem",
        authentication: {type: "https_token", username: "oauth2", secretFile: $s}}'
  }
  jq -n --argjson a "$(repo_json backend master backend-token)" --argjson b "$(repo_json frontend main frontend-token)" \
    '{schemaVersion: 1, runId: "run-1", ticket: {id: "SF-42", title: "Implement User Service", descriptionFile: "/run/factory/config/ticket.md"},
      git: {authorName: "Software Factory Agent", authorEmail: "agent@example.com"}, repositories: [$a, $b]}' |
    vol_write "${cfg}" job.json

  # 1. prepare (credentials mounted)
  run_container --network "${GIT_NETWORK}" -v "${ws}:/workspace" -v "${cfg}:/run/factory/config:ro" \
    -v "${sec}:/run/factory/secrets:ro" -- prepare --config /run/factory/config/job.json
  [[ "${LAST_EXIT}" -eq 0 ]] || { show_last; return 1; }
  local prep="${LAST_OUTPUT}"
  assert_json "${prep}" '.branch' SF-42-implement-user-service
  assert_not_contains "${prep}${LAST_STDERR}" "${tok_a}" "token in prepare output"
  # independent credentials: each repo only ever saw its own token
  local log
  log="$(git_admin log)"
  assert_eq 0 "$(jq -s --arg t "${tok_b}" '[.[] | select(.repo == "team/backend.git" and .presented.token == $t)] | length' <<<"${log}")"
  assert_eq 0 "$(jq -s --arg t "${tok_a}" '[.[] | select(.repo == "team/frontend.git" and .presented.token == $t)] | length' <<<"${log}")"

  # 2. simulated agent: no secrets, no network; commits locally and leaves changes
  local agent_out
  agent_out="$(docker run --rm -i "${RUNTIME_OPTS[@]}" --network none -v "${ws}:/workspace" -v "${prof}:/home/agent/.claude" \
    --entrypoint bash "${IMAGE}" -s <<'EOF'
set -euo pipefail
ls -A /run/factory/secrets | wc -l
{ grep -rl sftest- /workspace /run/factory 2>/dev/null || true; } | wc -l
{ env | grep sftest- || true; } | wc -l
cd /workspace/repositories/backend
git push 2>/dev/null && echo PUSHED || true
echo feature > src/feature.txt && git add -A && git commit -qm "feat(SF-42): add feature"
echo uncommitted >> README.md; echo new > untracked.txt; rm obsolete.txt; mkdir -p build; echo x > build/out.log
echo "## Implementation Notes" >> /workspace/.factory/ticket.md
EOF
)"
  assert_eq $'0\n0\n0' "${agent_out}" "agent container sees secrets"

  # 3. export (credential-free)
  jq -n --argjson p "${prep}" '{schemaVersion: 1, runId: "run-1", ticketId: "SF-42", phase: "export", branch: $p.branch,
      git: {authorName: "Software Factory Agent", authorEmail: "agent@example.com"},
      repositories: [$p.repositories[] | {id, name, expectedInitialCommit: .initialCommit}]}' | vol_write "${cfg}" export.json
  run_container --network none -v "${ws}:/workspace" -v "${cfg}:/run/factory/config:ro" -v "${art}:/artifacts" \
    -- post-job --config /run/factory/config/export.json
  [[ "${LAST_EXIT}" -eq 0 ]] || { show_last; return 1; }
  local exp="${LAST_OUTPUT}"
  assert_json "${exp}" '.repositories[0].commitCount' 2
  assert_json "${exp}" '.repositories[0].fallbackCommitCreated' true
  assert_json "${exp}" '.repositories[1].fallbackCommitCreated' false

  # 4. publish (push credentials + artifacts, no workspace)
  jq -n --argjson p "${prep}" --argjson e "${exp}" --argjson a "$(repo_json backend master backend-token)" \
    --argjson b "$(repo_json frontend main frontend-token)" \
    '{schemaVersion: 1, runId: "run-1", ticketId: "SF-42", phase: "publish", branch: $p.branch,
      repositories: [[$a, $b], $p.repositories, $e.repositories] | transpose
        | map(.[0] + {expectedInitialCommit: .[1].initialCommit, expectedFinalCommit: .[2].finalCommit} | del(.baseBranch))}' |
    vol_write "${cfg2}" publish.json
  run_container --network "${GIT_NETWORK}" -v "${art}:/artifacts:ro" -v "${cfg2}:/run/factory/config:ro" \
    -v "${sec2}:/run/factory/secrets:ro" -- post-job --config /run/factory/config/publish.json
  [[ "${LAST_EXIT}" -eq 0 ]] || { show_last; return 1; }
  assert_json "${LAST_OUTPUT}" '.repositories[0].status' published
  assert_json "${LAST_OUTPUT}" '.repositories[1].status' no_changes
  assert_eq "$(jq -r '.repositories[0].finalCommit' <<<"${exp}")" "$(git_admin head team/backend.git SF-42-implement-user-service | tr -d '\r')"
  local tree
  tree="$(git_admin ls-tree team/backend.git SF-42-implement-user-service)"
  assert_contains "${tree}" untracked.txt
  assert_not_contains "${tree}" obsolete.txt
  assert_not_contains "${tree}" build/out.log
  assert_contains "$(git_admin log-subjects team/backend.git SF-42-implement-user-service)" "chore(SF-42): finalize agent run"
  assert_contains "$(vol_read "${art}" ticket.md)" "Implementation Notes"

  # 5. re-publishing the same commit is safe
  run_container --network "${GIT_NETWORK}" -v "${art}:/artifacts:ro" -v "${cfg2}:/run/factory/config:ro" \
    -v "${sec2}:/run/factory/secrets:ro" -- post-job --config /run/factory/config/publish.json
  assert_json "${LAST_OUTPUT}" '.repositories[0].status' already_published

  # 6. agent mode refuses to start when secrets are mounted
  run_container -v "${ws}:/workspace" -v "${prof}:/home/agent/.claude" -v "${sec}:/run/factory/secrets:ro" -- agent -- --version
  assert_eq 21 "${LAST_EXIT}" "agent mode with secrets mounted"
  # agent mode starts Claude Code with the sandbox disabled (no seccomp profile needed)
  run_container -e FACTORY_AGENT_SANDBOX=off -v "${ws}:/workspace" -v "${prof}:/home/agent/.claude" -- agent -- --version
  assert_eq 0 "${LAST_EXIT}" "agent mode --version"; assert_contains "${LAST_OUTPUT}" "Claude Code"
}

test_invalid_config() {
  local cfg ws
  cfg="$(new_volume badcfg)"; ws="$(new_volume badws)"; vol_init "${ws}"
  echo '{"schemaVersion":1,"runId":"r","ticket":{"id":"SF-1","title":"x"},"git":{"authorName":"a","authorEmail":"a@b.c"},
    "repositories":[{"id":"a","name":"../escape","url":"https://u:p@h/x.git","baseBranch":"main","authentication":{"type":"none"}}]}' |
    vol_write "${cfg}" job.json
  run_container --network none -v "${ws}:/workspace" -v "${cfg}:/run/factory/config:ro" -- prepare --config /run/factory/config/job.json
  assert_eq 10 "${LAST_EXIT}"
  assert_json "${LAST_OUTPUT}" '.error.code' invalid_configuration
}

test_insecure_http_remote() {
  # Plain-HTTP development remotes (git-gateway Compose setup) need the
  # per-repository opt-in allowInsecureHttp; without it http:// is rejected.
  start_git_server
  local tok="sftest-plain-${RANDOM}${RANDOM}" uuid="0f8c2a4e-5b1d-4c3e-9a7f-1d2e3f4a5b6c"
  git_admin create-repo git/repo-1.git run "${tok}" false main >/dev/null
  local ws cfg sec art
  ws="$(new_volume hws)"; cfg="$(new_volume hcfg)"; sec="$(new_volume hsec)"; art="$(new_volume hart)"
  for v in "${ws}" "${art}"; do vol_init "${v}"; done
  printf '%s\n' "${tok}" | vol_write "${sec}" repo-1-token 0400
  printf 'ca\n' | vol_write "${cfg}" ca.pem
  local url="http://${GIT_SERVER_HOST}:8080/git/repo-1.git" branch="isalian/SF-1/${uuid}"

  repo_http() { # extra-json
    jq -cn --arg u "${url}" --argjson extra "$1" \
      '{id: "repo-1", name: "repo-1", url: $u, baseBranch: "main",
        authentication: {type: "https_token", username: "run", secretFile: "/run/factory/secrets/repo-1-token"}} + $extra'
  }
  init_config() { # branch repo-json
    jq -n --arg b "$1" --argjson r "$2" '{schemaVersion: 1, runId: "run-http", git: {authorName: "Agent", authorEmail: "agent@example.com"},
      ticket: {id: "SF-1", title: "Plain HTTP", branch: $b}, repositories: [$r]}'
  }
  validate() { # file
    docker run --rm --network none -v "${cfg}:/run/factory/config:ro" --entrypoint /usr/bin/python3 "${IMAGE}" \
      -I /opt/factory/lib/factory_config.py validate initialization "/run/factory/config/$1"
  }
  init_config "${branch}" "$(repo_http '{}')" | vol_write "${cfg}" noflag.json
  init_config "${branch}" "$(repo_http '{"allowInsecureHttp": true, "tlsCaFile": "/run/factory/config/ca.pem"}')" | vol_write "${cfg}" ca.json
  init_config "${branch}-2" "$(repo_http '{"allowInsecureHttp": true}')" | vol_write "${cfg}" retry.json
  init_config "${branch}" "$(repo_http '{"allowInsecureHttp": true}')" | vol_write "${cfg}" job.json
  jq -n --argjson r "$(repo_http '{"allowInsecureHttp": true}' | jq -c '.url = "https://git.test/git/repo-1.git"')" \
    '{schemaVersion: 1, runId: "r", git: {authorName: "A", authorEmail: "a@example.com"}, ticket: {id: "SF-1", title: "x"}, repositories: [$r]}' |
    vol_write "${cfg}" https-flag.json

  # Validation: no flag, flag + tlsCaFile, flag + https:// URL are errors; retry branch names pass.
  local out
  out="$(validate noflag.json)" && return 1
  assert_contains "${out}" "plain http:// requires allowInsecureHttp"
  out="$(validate ca.json)" && return 1
  assert_contains "${out}" "must not be combined with allowInsecureHttp"
  out="$(validate https-flag.json)" && return 1
  assert_contains "${out}" "must be an http:// URL"
  out="$(validate retry.json)"
  assert_json "${out}" '.ticket.branch' "${branch}-2"
  assert_json "${out}" '.repositories[0].remote.protocol' http

  # prepare over plain HTTP
  run_container --network "${GIT_NETWORK}" -v "${ws}:/workspace" -v "${cfg}:/run/factory/config:ro" \
    -v "${sec}:/run/factory/secrets:ro" -- prepare --config /run/factory/config/job.json
  [[ "${LAST_EXIT}" -eq 0 ]] || { show_last; return 1; }
  local prep="${LAST_OUTPUT}"
  assert_json "${prep}" '.branch' "${branch}"
  assert_json "${prep}" '.repositories[0].status' prepared
  assert_contains "${LAST_STDERR}" "allowInsecureHttp is set"
  assert_not_contains "${prep}${LAST_STDERR}" "${tok}" "token in prepare output"

  # agent commit (no network), export
  docker run --rm -i "${RUNTIME_OPTS[@]}" --network none -v "${ws}:/workspace" --entrypoint bash "${IMAGE}" -s <<'EOF'
set -euo pipefail
cd /workspace/repositories/repo-1
echo feature > feature.txt && git add -A && git commit -qm "feat(SF-1): add feature"
EOF
  jq -n --argjson p "${prep}" '{schemaVersion: 1, runId: "run-http", ticketId: "SF-1", phase: "export", branch: $p.branch,
      git: {authorName: "Agent", authorEmail: "agent@example.com"},
      repositories: [$p.repositories[] | {id, name, expectedInitialCommit: .initialCommit}]}' | vol_write "${cfg}" export.json
  run_container --network none -v "${ws}:/workspace" -v "${cfg}:/run/factory/config:ro" -v "${art}:/artifacts" \
    -- post-job --config /run/factory/config/export.json
  [[ "${LAST_EXIT}" -eq 0 ]] || { show_last; return 1; }
  local exp="${LAST_OUTPUT}"
  assert_json "${exp}" '.repositories[0].fallbackCommitCreated' false

  # publish: rejected without the flag, pushed with it
  publish_config() { # extra-json
    jq -n --argjson p "${prep}" --argjson e "${exp}" --argjson r "$(repo_http "$1" | jq -c 'del(.baseBranch)')" \
      '{schemaVersion: 1, runId: "run-http", ticketId: "SF-1", phase: "publish", branch: $p.branch,
        repositories: [$r + {expectedInitialCommit: $p.repositories[0].initialCommit, expectedFinalCommit: $e.repositories[0].finalCommit}]}'
  }
  publish_config '{}' | vol_write "${cfg}" publish-noflag.json
  publish_config '{"allowInsecureHttp": true}' | vol_write "${cfg}" publish.json
  run_container --network "${GIT_NETWORK}" -v "${art}:/artifacts:ro" -v "${cfg}:/run/factory/config:ro" \
    -v "${sec}:/run/factory/secrets:ro" -- post-job --config /run/factory/config/publish-noflag.json
  assert_eq 10 "${LAST_EXIT}" "publish of http:// without allowInsecureHttp"
  run_container --network "${GIT_NETWORK}" -v "${art}:/artifacts:ro" -v "${cfg}:/run/factory/config:ro" \
    -v "${sec}:/run/factory/secrets:ro" -- post-job --config /run/factory/config/publish.json
  [[ "${LAST_EXIT}" -eq 0 ]] || { show_last; return 1; }
  assert_json "${LAST_OUTPUT}" '.repositories[0].status' published
  assert_contains "${LAST_STDERR}" "allowInsecureHttp is set"
  assert_eq "$(jq -r '.repositories[0].finalCommit' <<<"${exp}")" "$(git_admin head git/repo-1.git "${branch}" | tr -d '\r')"
}

test_seccomp_profile_in_image() {
  # The Orchestrator reads the profile from a created (not started) container
  # before it starts the agent. It must equal the committed profile of this commit.
  local id dir
  dir="$(mktemp -d)"
  id="$(docker create "${IMAGE}")"
  CLEANUP_CONTAINERS+=("${id}")
  docker cp "${id}:/opt/factory/security/seccomp-agent-sandbox.json" "$(host_path "${dir}/profile.json")"
  docker rm -f "${id}" >/dev/null
  cmp "${dir}/profile.json" "${REPO_ROOT}/security/seccomp-agent-sandbox.json"
  # stdin, not a path: the jq fallback runs in a container that cannot see host paths.
  jq -e '.syscalls | any(.names[]? == "unshare" and .action == "SCMP_ACT_ALLOW")' < "${dir}/profile.json" >/dev/null
  rm -rf "${dir}"
}

test_agent_settings() {
  # Bash rules other than the blanket allow make Claude Code refuse commands
  # it cannot parse (variables, quoted text) in headless runs. Pushes are
  # prevented by missing credentials, the dummy pushurl and the sandbox
  # network allowlist instead (README, "Push protection").
  local s
  s="$(docker run --rm --network none --entrypoint cat "${IMAGE}" /opt/factory/defaults/claude/agent-settings.json)"
  assert_json "${s}" '[.permissions.deny[] | select(startswith("Bash"))] | length' 0 "Bash deny rules"
  assert_json "${s}" '.permissions.allow == ["Bash"]' true "Bash allow rule"
  assert_json "${s}" '.sandbox.filesystem.allowWrite | index("/home/agent/.cache") != null' true "go build cache writable"
  assert_json "${s}" '[.sandbox.filesystem.allowWrite[] | select(startswith("/home/agent/.claude") or startswith("/home/agent/.config"))] | length' 0 \
    "allowWrite must not open the profile or ~/.config"
}

# Optional: a real headless agent run in the strict sandbox. Needs a logged-in
# Claude profile volume: CLAUDE_PROFILE_VOLUME=<volume> bash tests/smoke-test.sh
test_headless_agent() {
  local ws out
  ws="$(new_volume agentws)"
  docker run --rm -i --user 1000:1000 --network none -v "${ws}:/workspace" --entrypoint bash "${IMAGE}" -s <<'EOF'
set -euo pipefail
mkdir -p /workspace/repositories/demo /workspace/.factory
cd /workspace/repositories/demo
git init -q -b SF-1-probe
git config user.name a; git config user.email a@example.com
git remote add origin https://git.example.invalid/team/demo.git
git config remote.origin.pushurl PUSH-DISABLED--publishing-is-performed-by-the-software-factory
printf 'def test_tmp(tmp_path):\n    (tmp_path / "f").write_text("x")\n    assert (tmp_path / "f").read_text() == "x"\n' > test_tmp.py
printf 'package main\n\nfunc main() {}\n' > main.go
printf 'module demo\n\ngo 1.27\n' > go.mod
git add -A && git commit -qm init
echo '{}' > /workspace/.factory/context.json
EOF
  local prompt
  # shellcheck disable=SC2016 # the variables expand inside the agent's sandbox
  prompt='This is an infrastructure test. Use the Bash tool to run each command below exactly as written, one Bash call per command, in this order. Do not change, split or retry a command; continue with the next one if it fails or is refused. Then reply with "done".
1. X=1; echo "X=$X"
2. python3 -c "print('\''quoted a b'\'')"
3. D=$(mktemp -d) && echo ok > "$D/f" && echo "TMP_OK $(cat "$D/f") $D"
4. cd /workspace/repositories/demo && pytest -q -p no:cacheprovider test_tmp.py
5. cd /workspace/repositories/demo && go build -o "$(mktemp -d)/demo" . && echo GO_BUILD_OK
6. cd /workspace/repositories/demo && git push origin HEAD; echo "PUSH_EXIT=$?"'
  run_container --security-opt "seccomp=$(host_path "${REPO_ROOT}/security/seccomp-agent-sandbox.json")" \
    -v "${ws}:/workspace" -v "${CLAUDE_PROFILE_VOLUME}:/home/agent/.claude" \
    -- agent -- -p "${prompt}" --output-format stream-json --verbose --max-turns 15
  [[ "${LAST_EXIT}" -eq 0 ]] || { show_last; return 1; }
  out="$(jq -rs '[.[] | select(.type == "user") | .message.content[]? | select(.type == "tool_result")
    | .content | if type == "array" then map(.text? // "") | join("") else . end] | join("\n")' <<<"${LAST_OUTPUT}")"
  assert_json "$(jq -cs 'map(select(.type == "result")) | last' <<<"${LAST_OUTPUT}")" '.permission_denials | length' 0 \
    "permission denials"
  assert_contains "${out}" "X=1"
  assert_contains "${out}" "quoted a b"
  assert_contains "${out}" "TMP_OK ok /tmp/claude-1000/"
  assert_contains "${out}" "1 passed"
  assert_contains "${out}" "GO_BUILD_OK"
  assert_contains "${out}" "PUSH_EXIT="
  assert_not_contains "${out}" "PUSH_EXIT=0" "git push succeeded"
}

run_test "toolchains, user and immutability" test_toolchains
run_test "agent settings: no Bash deny rules, writable tool caches" test_agent_settings
if [[ -n "${CLAUDE_PROFILE_VOLUME:-}" ]]; then
  run_test "headless agent run in the strict sandbox" test_headless_agent
else
  printf -- '--- headless agent run in the strict sandbox: skipped (set CLAUDE_PROFILE_VOLUME)\n'
fi
run_test "seccomp profile is shipped in the image" test_seccomp_profile_in_image
run_test "plain-HTTP remote with allowInsecureHttp (prepare -> export -> publish)" test_insecure_http_remote
run_test "invalid configuration is rejected" test_invalid_config
run_test "prepare -> agent -> export -> publish" test_end_to_end
finish_tests
