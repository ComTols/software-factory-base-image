# Report 005 – Plain-HTTP git-gateway remote for local development

Ticket: `005_git_gateway_plain_http_remote.md` · Target: Base Image

## Result

Repositories now accept the per-repository opt-in `allowInsecureHttp` in the
prepare and publish configuration. With it, an `http://` remote works for
that repository only. Without it, `http://` is still rejected in both phases.
The complete flow prepare → agent commit → export → publish was run against
the real git-gateway Compose setup (mock provider). The gateway accepted
the push, and the commit arrived at the mock provider.

| Acceptance criterion | Status |
|---|---|
| Prepare clones `http://<host>:<port>/git/<id>.git` with the flag, checks out `isalian/SF-1/<uuid>` from `baseBranch`, token not persisted | met. Covered by the smoke test (local test server, plain-HTTP listener) and by `tests/gateway-e2e.sh` (real gateway). The existing leak checks of prepare ran in both. |
| Publish pushes to the same URL with the flag; without the flag both phases reject `http://` | met. Without the flag, prepare validation and publish both exit 10 (smoke test). With the flag, publish reports `published`, and a second publish reports `already_published`. |
| `isalian/<ticket-key>/<uuid>` and `…/<uuid>-2` pass branch validation | met. No change was needed. Both forms are checked in the smoke test. |
| Smoke test or documented manual test of prepare → export → publish against the git-gateway Compose setup | met as a documented manual test: `tests/gateway-e2e.sh` (README, "Build, test, CI"). It is not in CI because it needs the git-gateway repository. |

## Behaviour

With `"allowInsecureHttp": true` on a repository:

- **URL validation.** The URL must be `http://host[:port]/path`. The checks
  are as strict as for `https://` (`HTTP_URL_RE` mirrors `HTTPS_URL_RE`):
  no userinfo, query, fragment, whitespace, control characters or `.`/`..`
  segments.
- **Configuration errors:**
  - the flag together with an `https://` URL. This prevents a redirect
    from an https remote down to http with the token;
  - the flag together with `ssh` authentication;
  - the flag together with `tlsCaFile`.
- **Credential helper.** It now gets the protocol from the validated
  remote (`FACTORY_GIT_CRED_PROTOCOL=http`). It answers only for exactly
  that host:port and path. Other hosts, for example after a redirect, get
  no token.
- **Git transport.** `protocol.http.allow=never` is now set explicitly for
  all remote commands. Only for a repository with the flag,
  `-c protocol.http.allow=always` follows it (new per-repository array
  `GIT_TRANSPORT_ARGS`, reset by `git_auth_reset`).
- **Warning.** Prepare and publish log a WARN line per repository:
  `allowInsecureHttp is set; Git uses plain HTTP and sends the token to <url> without TLS (development remotes only)`.

Without the flag nothing changes. A `http://` URL fails with
`must be an https:// URL … (plain http:// requires allowInsecureHttp)`.

## Changes

| File | Change |
|---|---|
| `schemas/initialization.schema.json` | New `$defs/allowInsecureHttp` (boolean, default false), used in `repository`. The `remoteUrl` description mentions it. |
| `schemas/post-job.schema.json` | `publishRepository.allowInsecureHttp` (same definition). |
| `scripts/lib/factory_config.py` | `HTTP_URL_RE`. `parse_remote_url(..., allow_insecure_http)` returns `protocol: "http"`. `check_repositories` enforces the combination rules and normalizes `allowInsecureHttp` to a boolean. |
| `scripts/lib/git.sh` | `protocol.http.allow=never` in `GIT_PROTOCOL_ARGS`; `GIT_TRANSPORT_ARGS`; `repo_allows_insecure_http`; the credential protocol comes from `.remote.protocol`. |
| `scripts/lib/git-credential-factory` | Comment only (protocol `http` for opted-in repositories). The matching logic was already exact. |
| `scripts/prepare-workspace.sh`, `scripts/publish-workspace.sh` | Warning when the flag is used. |
| `tests/fixtures/git-server/server.py`, `admin.sh` | Optional plain-HTTP listener `--http-port` (8080) that serves the same repositories and tokens. |
| `tests/smoke-test.sh` | New test `plain-HTTP remote with allowInsecureHttp (prepare -> export -> publish)`. It covers the validation errors (no flag, flag + `tlsCaFile`, flag + `https://`), the retry branch `…-2`, prepare with warning and without token leak, export, publish rejected without the flag (exit 10), and publish with the flag. It also checks the remote head. |
| `tests/gateway-e2e.sh` | New manual test against the git-gateway Compose setup (see below). |
| `tests/lib/testlib.sh` | Git server, network and fixture volume get unique names per test, and cleanup also removes everything with the run's `TEST_ID` prefix. Before, a second test with its own Git server collided with the first one (exit 125). Resources created inside test subshells were also never removed, because `run_test` runs tests in subshells. That explains the many old `sft…` volumes. |
| `README.md` | Section "Configuration": the flag and its rules. Section "Build, test, CI": how and when to run `tests/gateway-e2e.sh`. |

## Verification

- `IMAGE=factory-base-image:dev bash tests/smoke-test.sh`: **6 passed, 0 failed**.
  The headless agent test from report 001 was skipped (no `CLAUDE_PROFILE_VOLUME`).
  No test containers, networks or volumes are left behind.
- `IMAGE=factory-base-image:dev bash tests/gateway-e2e.sh`: **1 passed**. The test:
  1. starts the gateway as its own Compose project (`<TEST_ID>-gg`), with no
     host ports, a fresh database and a fresh `GG_ENCRYPTION_KEY`;
  2. registers provider, credential and repository and issues a run
     authorization for `isalian/SF-1/<uuid>`;
  3. prepares from `http://gateway:8081/git/<id>.git` with the `gg_run_…`
     token, then runs an agent commit, export, publish (`published`) and
     publish again (`already_published`);
  4. checks that the commit is in the mock upstream on that branch, then
     removes the Compose project.
- An earlier manual run of the same flow returned:
  `published`, `remoteCommitBefore: null`, `remoteCommitAfter` = `finalCommit`,
  and the mock upstream `ls-remote` showed the commit on
  `refs/heads/isalian/SF-1/<uuid>`.
- `shellcheck -S warning` on the changed scripts: no new findings. Existing
  SC2034 warnings in `testlib.sh` (library variables) remain.

## Open points

- **Port in the ticket.** The ticket names `:8083`. In
  `git-gateway/docker-compose.yml` the Git listener is on `8081`, and the
  management API on `8080`. 8083 is probably the Orchestrator's Compose
  mapping. This makes no difference to the image, which takes any port from
  the URL.
- **The gateway accepts only pushes that create the branch.** Publish works
  with that: it reads the remote head first and pushes only when the branch
  is absent or behind. A run whose remote branch already exists with a
  different commit fails with `remote_diverged`/`git_push_failed`, not with
  a fast-forward. That matches the gateway's "one new branch per run"
  model, since `…-2` retries use new branches.
- **Not tested.** `allowInsecureHttp` together with
  `authentication: {"type": "none"}`. It is allowed and uses the same code
  path, but there is no test for it.
- **The gateway test is manual.** It builds the gateway images, so the
  first run takes a few minutes. If it should run in CI, the git-gateway
  images would have to be published or checked out in the workflow.
- **Uncommitted work.** The changes from tickets 001/002 are still
  uncommitted in the same working tree. Nothing is committed yet.
