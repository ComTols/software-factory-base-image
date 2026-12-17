# Base image ticket · Make the HTTPS Git test server usable as a local development remote

## Context

For a local end-to-end test of the whole factory (2026-12-16) a Git remote reachable from the agent containers
and pushable with credentials is needed. `tests/fixtures/git-server` already provides this, but only for the smoke
test: the certificate is issued for `git.test`, which the default Docker bridge cannot resolve, and the
setup lives in ad-hoc `docker exec` commands.

What was needed to make it work as a dev remote:

```bash
docker run -d --name sf-test-gitserver -p 8443:8443 \
  -v <repo>/tests/fixtures/git-server:/fixtures:ro --entrypoint bash factory-base-image:dev -c '
  ...; openssl req ... -subj "/CN=host.docker.internal" \
       -addext "subjectAltName=DNS:host.docker.internal,DNS:localhost" ...
  bash /fixtures/admin.sh create-repo demo.git oauth2 tok-demo false main
  exec bash /fixtures/admin.sh serve'
```

plus a Manager credential file with `https_token` and the exported `caCert`. With that the full flow
(prepare → agent → export → publish) worked.

## Acceptance criteria

- [ ] `admin.sh init` takes the host names for the certificate (default stays `git.test`).
- [ ] A documented one-liner / compose file starts the server for local development, creates a repository and
      prints the remote URL, the token and the CA certificate in the formats the Manager
      (`MANAGER_GIT_CREDENTIALS_FILE`) and the Orchestrator mock (`ORCH_GIT_CREDENTIALS_FILE`) expect.
- [ ] Clearly marked as test/dev only (synthetic tokens, logs credentials).
