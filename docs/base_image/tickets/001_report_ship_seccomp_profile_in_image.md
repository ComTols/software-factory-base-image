# Report 001 – Ship the agent seccomp profile inside the image

Ticket: `001_ship_seccomp_profile_in_image.md` · Target: Base Image · Priority: low

## Result

The agent seccomp profile is now part of the image at a fixed path:

```text
/opt/factory/security/seccomp-agent-sandbox.json   (root:root, 0644)
```

Acceptance criterion: met. `docker create` of the image followed by
`docker cp` of that path yields a file that is byte-identical to
`security/seccomp-agent-sandbox.json` in the repository at the same commit.
Verified locally with the image built from this change (`factory-base-image:dev`):

```text
docker create factory-base-image:dev  -> docker cp -> cmp: IDENTICAL
```

## Changes

| File | Change |
|---|---|
| `Dockerfile` | `COPY` of `security/seccomp-agent-sandbox.json` to `/opt/factory/security/`, root-owned, 0644, in the infrastructure block. |
| `README.md` | Image contract: the path is listed in the filesystem layout. Section "Execution modes": the strict mode uses the in-image path, and a `docker create` / `docker cp` recipe shows how the Orchestrator reads it. The `docker run` example now uses the copied file. |
| `scripts/entrypoint.sh` | The sandbox-unavailable error (exit 20) names the in-image path instead of the repository-relative path. It also pointed to `docs/orchestrator-integration.md`, which does not exist in this repository; that reference is removed. |
| `tests/smoke-test.sh` | New test `seccomp profile is shipped in the image`: `docker create` + `docker cp` from the image, `cmp` against the repository file, and a check that the `unshare` allow-rule is present. |
| `.github/workflows/build-and-publish.yml` | New CI step `python3 security/generate-seccomp-profile.py --check` before the image build. It fails when the committed profile is not what the generator produces from the pinned moby commit. This keeps the image's profile in sync with the sandbox requirements of the same commit. |

No Orchestrator code is changed here. The Orchestrator side (reading the profile
from the image and making `ORCH_AGENT_SECCOMP_PROFILE` an optional override) is outside this
repository.

## Verification

- `bash -n` on the changed shell scripts: passed.
- `docker build -t factory-base-image:dev .`: succeeded; the new COPY layer is in
  the build and the file is present in the image.
- `docker create` / `docker cp` / `cmp` against the repository file: identical.
- Full smoke test (`IMAGE=factory-base-image:dev bash tests/smoke-test.sh`):
  4 passed, 0 failed, including the new `seccomp profile is shipped in the image`.
- `python security/generate-seccomp-profile.py --check`: "is up to date", exit 0.
  The check downloads the moby profile, so it needs network access.

Two problems in the new smoke-test function were found and fixed during this run:
the Windows `jq.exe` could not open Git-Bash paths (`/tmp/...`), and the `jq`
fallback runs in a container that cannot see host paths. The function now passes
the profile to `jq` on stdin and converts the `docker cp` target with `host_path`.

## Open points

- **Ticket text vs. repository:** the ticket mentions `make seccomp-profile`. There
  is no `Makefile` in this repository, and `.dockerignore` already excludes one.
  Nothing was added for it. The profile is generated with
  `python3 security/generate-seccomp-profile.py`. The Orchestrator's
  `ORCH_AGENT_SECCOMP_PROFILE` setting can become an optional override once it reads
  the in-image path. Not done here: the Orchestrator change.
- **Pre-existing dangling reference:** `security/generate-seccomp-profile.py` (module
  docstring) refers to `docs/security.md`, which does not exist. It was already the
  case before this change and was not touched.
- **Windows host:** `python3` is not available on the Windows development host
  (Microsoft Store alias). The check was run with `python`, which resolves to
  Python 3.15.3.
