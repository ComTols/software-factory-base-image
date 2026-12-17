# Software Factory agent base image

An Ubuntu 24.04 development image with the unmodified Claude Code CLI, plus
scripts that prepare ticket workspaces, run Claude Code, and publish the
resulting Git changes. An external Orchestrator creates the containers and
their mounts. The image never starts other containers.

## Contents

| Area | Tools (versions pinned in the `Dockerfile`) |
|---|---|
| Base | Ubuntu 24.04 (pinned by digest; apt packages come from `snapshot.ubuntu.com` at a fixed timestamp) |
| Linux | bash, coreutils, git, git-lfs, ssh, curl, wget, jq, yq, ripgrep, fd, tree, rsync, parallel, make, cmake, ninja, gcc/g++, clang/LLVM, gdb, shellcheck, shfmt, DNS and network tools, common `-dev` headers |
| Go | Go 1.27, gopls, golangci-lint, gofumpt, goimports, staticcheck, dlv, govulncheck, mockgen, gotests, ogen, oapi-codegen, sqlc, air, protoc, protoc-gen-go, protoc-gen-go-grpc |
| JS/TS | Node.js 26 LTS, npm, pnpm, Yarn 1 (honours a project's `yarnPath`), TypeScript, Angular CLI, ESLint, Prettier |
| Python | Python 3.12, pip, venv, pipx, plus uv, pytest, ruff, mypy and black (each in its own pipx environment) |
| Rust | Rust 1.100 with rustfmt and clippy (toolchain is read-only, `CARGO_HOME` is per user) |
| Java | OpenJDK 21, Maven 3.10 (projects bring their own Gradle wrapper) |
| Claude Code | `@anthropic-ai/claude-code` 2.1.345 via npm; auto-update disabled |

The Docker image runs on linux/amd64 only. Separately, Go can cross-compile
from inside it:

- **Pure Go:** works for any GOOS/GOARCH. The smoke test builds linux/amd64,
  linux/arm64, windows/amd64 and windows/arm64.
- **CGO:** tested only for linux/arm64 (`CC=aarch64-linux-gnu-gcc`) and
  windows/amd64 (`CC=x86_64-w64-mingw32-gcc`). CGO for windows/arm64 is not
  supported.

To update a tool, change its version and checksum in the `Dockerfile`, and
`UBUNTU_SNAPSHOT` for apt packages. `docker run --rm <image> info` prints the
installed versions.

## User and filesystem

The container runs as user `agent` (UID/GID **1000:1000**) and refuses to run
as root. The image has no sudo. `/opt/factory` and `/etc/claude-code` belong
to root, so the agent cannot change them.

```text
/workspace/repositories/<name>    cloned repositories (temporary volume)
/workspace/.factory/ticket.md     ticket Markdown, editable by the agent
/workspace/.factory/context.json  non-secret run metadata (mode 0444)
/home/agent/.claude               Claude profile (CLAUDE_CONFIG_DIR; persistent volume)
/artifacts                        export output: bundles, ticket.md, export-result.json
/opt/factory/{bin,lib,schemas,defaults}
/opt/factory/security/seccomp-agent-sandbox.json   agent seccomp profile (image contract; see below)
/run/factory/config               configuration files (read-only mount)
/run/factory/secrets              Git credentials (read-only mount; trusted phases only)
```

`CLAUDE_CONFIG_DIR=/home/agent/.claude` makes Claude Code keep
`.credentials.json` and `.claude.json` inside the mounted profile directory.
This is the only data meant to persist between runs.

## Execution modes

The entrypoint is `/opt/factory/bin/entrypoint.sh <mode>`, wrapped by tini.
Each container runs one mode and exits when it is done.

| Mode | Command | Mounts | Credentials |
|---|---|---|---|
| prepare | `prepare --config /run/factory/config/job.json` | workspace (rw), config (ro), secrets (ro), network | clone credentials |
| agent | `agent -- <claude args...>` | workspace (rw), profile (rw) | **none**: refuses to start if `/run/factory/secrets` is non-empty or credential-like environment variables are set |
| profile | `profile [-- <claude args>]` | profile (rw); needs a TTY (`-it`) | none |
| export | `post-job --config /run/factory/config/export.json` | workspace (rw), config (ro), empty artifacts volume (rw) | **none** |
| publish | `post-job --config /run/factory/config/publish.json` | artifacts (ro), config (ro), secrets (ro), network; **no workspace** | push credentials |
| utilities | `branch-name --ticket-id SF-42 --title "..."`, `info`, `help` | none | none |

Agent mode `exec`s Claude Code as follows. The Orchestrator's arguments are
passed through unchanged, with no shell evaluation:

```text
claude --settings <agent settings JSON> --setting-sources user --strict-mcp-config <orchestrator args...>
```

This means a repository's own `.claude/settings*.json` and `.mcp.json` are
ignored. Managed settings in `/etc/claude-code/managed-settings.json` do the
following:

- deny Claude's Read and Edit tools access to the credential file and
  `/run/factory`;
- allow only managed hooks;
- disable bypass-permissions mode.

`FACTORY_AGENT_SANDBOX` controls the Claude Code Bash sandbox (bubblewrap):

- `strict` (default) needs the seccomp profile
  `/opt/factory/security/seccomp-agent-sandbox.json`, which the image ships
  and which matches the image version. This is Docker's default profile
  plus the user-namespace syscalls; it adds no capabilities and does not
  make the container privileged.

  Docker applies seccomp profiles on the client side, so the Orchestrator
  must read the profile before it creates the agent container:

  ```bash
  id=$(docker create ghcr.io/<owner>/<repo>:v0.0.1)
  docker cp "${id}:/opt/factory/security/seccomp-agent-sandbox.json" ./seccomp-agent-sandbox.json
  docker rm "${id}"
  ```

  The copy in the repository (`security/seccomp-agent-sandbox.json`) is
  identical to the one in the image of the same commit. CI checks that it is
  up to date with `security/generate-seccomp-profile.py --check`.
- `weak` uses `enableWeakerNestedSandbox`.
- `off` relies on container isolation only.

Agent mode exits with code 20 if the sandbox cannot start.
`FACTORY_AGENT_ALLOWED_DOMAINS` adds hosts to the sandbox's network
allowlist, which covers the common package registries by default.

With the sandbox on (`strict`, `weak`), the agent settings allow every Bash
command in advance (`permissions.allow: ["Bash"]`), because every command
runs inside the sandbox (`allowUnsandboxedCommands: false`).
`autoAllowBashIfSandboxed` alone is not enough. Claude Code 2.1.345 still asks
for approval for commands it cannot analyse, for example `X=1; echo "$X"` or
`D=$(mktemp -d) && cd "$D"`, and a headless run denies every such request.
The `Read`/`Edit` deny rules for the profile and `/run/factory` still apply
to Bash commands. With `off`, the allow rule is removed again.

Inside the sandbox, Bash commands can write only to the following places:

- `/workspace`;
- the per-user temporary directory that Claude Code creates
  (`/tmp/claude-1000`; `TMPDIR` points there, so `mktemp -d`, pytest's
  `tmp_path` and other `TMPDIR` users work);
- the tool caches below the home directory listed in
  `sandbox.filesystem.allowWrite`: `~/.cache` (Go build cache, pip, uv,
  yarn), `~/.local`, `~/go`, `~/.cargo`, `~/.npm`, `~/.m2`, `~/.gradle`.
  The entrypoint creates these directories before Claude Code starts,
  because the sandbox can only bind directories that exist.

`/tmp` itself stays read-only. `~/.config` stays read-only on purpose:
Git reads `~/.config/git/config`, and Claude Code runs Git outside the
sandbox. The container is removed after the run, so nothing written to
the caches outlives the run.

### Push protection

The agent phase cannot publish. This does not rely on Claude Code
permission rules. Rules such as `Bash(git push *)` were removed, because
they made headless runs refuse ordinary commands. Instead, the following
protections apply:

1. **No credentials (primary).** The Orchestrator mounts no secrets.
   Agent mode refuses to start if `/run/factory/secrets` is not empty, if
   `SSH_AUTH_SOCK` is set, or if credential-like environment variables are
   set. `prepare` checks that no token remains in `.git`.
2. **Dummy push URL.** `prepare` sets `remote.origin.pushurl` to
   `PUSH-DISABLED--publishing-is-performed-by-the-software-factory`, so a
   plain `git push` fails immediately.
3. **Network allowlist.** The sandbox allows only the package registries
   and the hosts in `FACTORY_AGENT_ALLOWED_DOMAINS`. The Git host is not
   reachable unless the Orchestrator adds it.
4. **Separate publish phase.** Only `publish` holds push credentials. It
   pushes the exported bundle as a fast-forward. A remote branch that has
   moved is rejected, never rebased.

`defaults/agent-instructions.md` also tells the agent never to push.
`defaults/agent-instructions.md` is a template that the Orchestrator can
pass with `--append-system-prompt`.

Example (headless):

```bash
docker run --rm --user 1000:1000 --cap-drop ALL --security-opt no-new-privileges:true \
  --security-opt seccomp=./seccomp-agent-sandbox.json \
  -v ws-run1:/workspace -v claude-profile:/home/agent/.claude \
  ghcr.io/<owner>/<repo>:v0.0.1 agent -- -p "Implement the ticket" --output-format stream-json --verbose
```

Interactive profile (login, logout, configuration):

```bash
docker run --rm -it --user 1000:1000 -v claude-profile:/home/agent/.claude ghcr.io/<owner>/<repo>:v0.0.1 profile
```

## Configuration

Configuration is passed as JSON files with `--config <absolute path>`. Secrets
are files below `/run/factory/secrets/`, referenced by path, never by value.
The files are validated against `schemas/*.schema.json` and some semantic
rules before any side effect: unique repository names that are plain
directory names, valid branch names, URLs without embedded credentials, and
secret paths under `/run/factory/secrets`. See `examples/`.

- `initialization.json` (prepare): ticket `{id, title, branch?,
  descriptionFile?}`, git author, and per-repository `{id, name, url,
  baseBranch, authentication, tlsCaFile?, allowInsecureHttp?}`. Authentication is one of:
  - `{"type":"none"}`
  - `{"type":"https_token","username":"oauth2","secretFile":"..."}`
  - `{"type":"ssh","privateKeyFile":"...","knownHostsFile":"..."}`
    (strict host-key checking)
- `post-job-export.json`: `phase: "export"`, branch, git author,
  `repositories[{id, name, expectedInitialCommit}]`.
- `post-job-publish.json`: `phase: "publish"`, branch, and per repository
  `url`, `authentication`, `expectedInitialCommit`, optional
  `expectedFinalCommit`, `tlsCaFile` and `allowInsecureHttp`.

**Plain-HTTP remotes (development only).** Remote URLs must be `https://`,
unless a repository sets `"allowInsecureHttp": true`. The local git-gateway
Compose setup, for example, serves Git at `http://host:port/git/<id>.git`.
With the flag set:

- the URL must be `http://host[:port]/path`, checked as strictly as
  `https://`: no userinfo, query, fragment or `.`/`..` segments;
- `https://`, `ssh` authentication and `tlsCaFile` together with the flag
  are configuration errors;
- Git may use plain HTTP (`protocol.http.allow=always`) for that
  repository's commands only. For every other repository it stays `never`;
- the credential helper answers only for protocol `http` and exactly that
  host and path;
- prepare and publish log a warning, because the token is sent without TLS.

The same flag must be set in the prepare and the publish configuration.

If `ticket.branch` is omitted, the branch name is `<ID>-<slug-of-title>`,
for example `SF-42-implement-user-service`. The prepare result reports the
branch, which the Orchestrator should persist and pass explicitly on later
runs.

## Workflow and credential handling

1. **prepare** clones each repository with only its own credentials. Tokens
   come from a static credential helper (`lib/git-credential-factory`) that
   answers only for the configured protocol, host and repository path. Git
   runs with `env -i`, a root-owned global config and `-c` options, so
   nothing is written to `.git/config`, remote URLs or the environment. If
   the ticket branch exists on the remote it is checked out; otherwise it is
   created from `baseBranch`. The script then:
   - sets the commit author;
   - sets a dummy `pushurl`;
   - checks that no token remains in `.git` or `.factory`;
   - writes `ticket.md` and `context.json`.
2. **agent** has no Git credentials and can only commit locally.
3. **export** neutralizes hooks, fsmonitor and signing, then:
   - verifies the branch and that `expectedInitialCommit` is still an
     ancestor;
   - stages everything (`git add --all`, which respects `.gitignore`);
   - creates the fallback commit `chore(<ticket>): finalize agent run` only
     if something changed;
   - writes a full Git bundle per repository plus `ticket.md` (a regular
     UTF-8 file, symlinks rejected) to `/artifacts`.
4. **publish** works in a fresh bare repository with an empty template, not
   in the agent's repository. It imports the bundle (with
   `transfer.fsckObjects`, no checkout) and verifies the ancestry and
   `expectedFinalCommit`. It then pushes the branch as a fast-forward,
   without force, and re-reads the remote head. Re-publishing the same
   commit reports `already_published`. A remote branch that has moved in the
   meantime is rejected, never rebased.

## Results and exit codes

Each script prints one JSON document to stdout (`schemas/result.schema.json`)
and writes diagnostics to stderr.

| Code | Meaning |
|---|---|
| 0 | success |
| 1 | internal error |
| 2 | usage error |
| 10 | invalid configuration (including unusable secret files) |
| 11 | workspace initialization failure |
| 12 | Git authentication failure |
| 13 | Git clone/fetch failure |
| 14 | invalid branch or repository state (wrong branch, history rewritten, …) |
| 15 | commit or export failure |
| 16 | Git push failure (rejected, remote diverged) |
| 17 | invalid ticket output |
| 18 | partial publish failure (some repositories pushed, some failed; nothing rolled back) |
| 20 | Claude sandbox unavailable (agent mode) |
| 21 | runtime environment violation (root, secrets mounted in agent/profile mode, no TTY) |

Repository statuses are `prepared`, `exported`, `published`,
`already_published`, `no_changes`, `failed` and `not_attempted`.

## Build, test, CI

```bash
docker buildx build --load -t factory-base-image:dev .
IMAGE=factory-base-image:dev bash tests/smoke-test.sh   # needs Docker; uses a local HTTPS (+ plain HTTP) git test server
# Manual, not in CI: full flow against the git-gateway Compose setup (mock provider, plain HTTP).
# Needs ../git-gateway; starts and removes its own Compose project without host ports.
IMAGE=factory-base-image:dev GIT_GATEWAY_DIR=../git-gateway bash tests/gateway-e2e.sh
```

Run `tests/gateway-e2e.sh` after a change of the image's Git version. The
gateway rejects push options, signed, atomic and multi-ref pushes, tags and
shallow pushes. If Git starts to send such a capability, the publish step
of this test fails.

On every push to `master`, `.github/workflows/build-and-publish.yml` does the
following:

1. Allocates the next patch tag with `ci/allocate-version.sh`. It reads
   valid `vX.Y.Z` tags, increments the patch number (comparing versions
   numerically), and starts at `v0.0.1` if there are none. The tag is
   annotated with the commit and run ID. A rerun reuses the tag already on
   the commit. If a concurrent run claims the tag first, the script retries
   up to 10 times.
2. Builds and smoke-tests the image.
3. Pushes `ghcr.io/<owner>/<repo>:vX.Y.Z` and `:sha-<commit>`, using
   `GITHUB_TOKEN`. There is no `latest` tag.

Pull requests are built and tested but not published. If a build fails, its
tag stays reserved and is not reused. The repository must allow
`GITHUB_TOKEN` to push tags; tag rulesets need a bypass for GitHub Actions.

## Known limitations

- The Claude credential file is readable by any process running as the
  agent user. The deny rules only restrict Claude's built-in tools. Bash
  commands are kept away from it only while the bubblewrap sandbox is
  active, which needs the custom seccomp profile.
  - Testing so far: bubblewrap starts under that profile. In a headless
    run with a logged-in profile (2026-12-16, Claude Code 2.1.345), a
    sandboxed `wc -c` of the credential file failed with "Permission
    denied", even with all permission deny rules removed. The optional
    smoke test (`CLAUDE_PROFILE_VOLUME`) covers the Bash and temp
    behaviour, not this read check.
  - With `FACTORY_AGENT_SANDBOX=off`, agent-run code can read the Claude
    credentials.
- `context.json` is read-only only by file mode; the agent can change it.
  Later phases do not trust it.
- Export bundles contain the full branch history, which can be large.
- The following are not supported: submodules, publishing Git LFS objects,
  IPv6 literal hosts in URLs, linux/arm64 image builds, CGO for
  windows/arm64.
- The profile volume persists user-installed Claude plugins and user
  settings across runs. Hooks from them are blocked by managed settings.
- Docker runtime settings are the Orchestrator's responsibility:
  - non-root user;
  - `--cap-drop ALL` and `no-new-privileges`;
  - no Docker socket;
  - no secrets mounted into agent containers;
  - separate, per-run workspace and artifact volumes that are removed after
    the run.
