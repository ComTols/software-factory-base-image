# Base image ticket · Accept a plain-HTTP git-gateway remote for local development

## Context

The Orchestrator now clones and publishes exclusively through the **git-gateway** (see the Orchestrator
README, "Git gateway"). Prepare and publish phases receive:

- the gateway repository URL `<GG_GIT_PUBLIC_BASE_URL>/<repositoryId>.git` as the only remote,
- `authentication: {"type": "https_token", "username": "run", "secretFile": ".../repo-1-token"}` with the
  temporary run token (`gg_run_…`) as secret,
- `ticket.branch` = `isalian/<ticket-key>/<run-id>` and `baseBranch` = the target branch.

The current base image needs no change for a gateway that is served over **https** (production: TLS is
terminated at the ingress; a private CA can be passed as `tlsCaFile`, Orchestrator variable
`GIT_GATEWAY_GIT_CA_FILE`). The publish phase already does what the gateway's push policy allows: one
non-forced push with the explicit refspec `refs/factory/candidate:refs/heads/<branch>`, no tags, from a full
(non-shallow) bundle. The Orchestrator verified this flow against a git-gateway (mock provider) with plain
`git`.

The local development gateway (and its Compose setup) serves the Git listener over **plain HTTP**
(`http://localhost:8083/git/...`, from containers `http://host.docker.internal:8083/git/...`).
`factory_config.py parse_remote_url` accepts only `https://` URLs and `GIT_PROTOCOL_ARGS` allows only
`https`/`ssh`. Prepare therefore fails with "must be an https:// URL" and no local end-to-end run through the
gateway is possible.

## Requested change (minimal)

An explicit per-repository opt-in for plain HTTP, used only for development gateways:

- New optional boolean `allowInsecureHttp` (default `false`) on repository objects of
  `initialization.schema.json` (prepare) and `publishRepository` in `post-job.schema.json` (publish).
  The Orchestrator already sends `"allowInsecureHttp": true` exactly when the gateway URL starts with
  `http://` (it is omitted otherwise, so https setups are unaffected).
- With the flag set, `parse_remote_url` accepts `http://host[:port]/path` with the same strictness as https
  (no userinfo, query, fragment, control characters), and the `https_token` credential helper answers for
  protocol `http` and exactly that host/path (`FACTORY_GIT_CRED_PROTOCOL=http`).
- Only for that repository's Git invocations: `-c protocol.http.allow=always`. Without the flag
  `protocol.http.allow` stays `never`.
- `tlsCaFile` together with `allowInsecureHttp` is a configuration error.
- Log a warning in prepare/publish when the flag is used (token sent without TLS).

## Acceptance criteria

- [ ] Prepare clones `http://<host>:<port>/git/<id>.git` with `allowInsecureHttp: true`, checks out the new
      branch `isalian/SF-1/<uuid>` from `baseBranch`, and the token is not persisted (existing checks).
- [ ] Publish pushes to the same URL with the flag; without the flag both phases still reject `http://`.
- [ ] A branch name of the form `isalian/<ticket-key>/<uuid>` (and `…/<uuid>-2` for retries) passes the
      branch validation (it already should: ≤ 120 characters, `[A-Za-z0-9._/-]`).
- [ ] Smoke test (or documented manual test) of prepare → export → publish against the git-gateway Compose
      setup (`git-gateway/docker-compose.yml`, mock provider), so a Git version change that adds an
      unsupported push capability is noticed. The gateway rejects push options, signed pushes, atomic/multi-ref
      pushes, tags and shallow pushes.

## Not requested

- No change to the agent phase: it never receives the run token, and the instruction to write the pull request
  description to `/workspace/.factory/pull-request.md` is part of the Orchestrator's prompt. The Orchestrator
  reads that file from the export container (regular file, size-limited).
- The export phase's fallback commit stays as it is: the Orchestrator treats `fallbackCommitCreated: true` as
  "the agent left uncommitted changes" and does not publish such a run.
