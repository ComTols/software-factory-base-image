# Base image ticket · `/tmp/claude` is read-only inside the agent's Bash sandbox

## Context

In the same DT-2 run (2026-12-16, `v0.0.3`, sandbox `strict`) one sandboxed Bash call printed:

```text
mkdir: cannot create directory '/tmp/claude': Read-only file system
```

The Orchestrator does not set a read-only root filesystem or tmpfs mounts for the agent container, so the
restriction comes from the Claude Code bubblewrap sandbox configuration of the image. Tools that use `TMPDIR`/`/tmp`
(pytest's tmp_path, Go build cache, npm, compilers) can fail or behave differently in the agent phase than in the
smoke test.

## Acceptance criteria

- [ ] Find out which path the sandbox expects to be writable for temporary files (`/tmp/claude` or `$TMPDIR`) and
      make it writable inside the sandbox (e.g. `sandbox.filesystem.allowWrite` for a per-run temp directory, and
      `TMPDIR` pointing there), without opening `/tmp` of the container globally if that is not wanted.
- [ ] Smoke test in agent mode with `strict` sandbox: `mktemp -d`, `python3 -m pytest` using `tmp_path`, and
      `go build` with the default cache succeed.
