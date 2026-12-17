# Report 002 – `/tmp/claude` is read-only inside the agent's Bash sandbox

Ticket: `002_sandbox_tmp_not_writable.md` · Target: Base Image

## Result

`/tmp/claude` is not the sandbox's temporary directory. It was never meant
to be writable. Claude Code creates a per-user directory `/tmp/claude-1000`,
points `TMPDIR` to it, and makes it writable in the sandbox. `mktemp -d` and
pytest's `tmp_path` already worked.

The investigation found a real gap that the ticket had predicted: the tool
caches in the home directory were read-only in the sandbox.
`go build` failed:

```text
failed to initialize build cache at /home/agent/.cache/go-build: mkdir /home/agent/.cache/go-build: read-only file system
```

These caches are now writable. `/tmp` and `~/.config` stay read-only.

| Acceptance criterion | Status |
|---|---|
| Find out which temp path the sandbox expects, make it writable, keep `/tmp` closed | met. The temp path is `/tmp/claude-1000` (`TMPDIR`), and it is writable without changes. `/tmp` stays read-only. In addition, the tool caches below `$HOME` are now writable through `sandbox.filesystem.allowWrite`. |
| Smoke test in agent mode with `strict`: `mktemp -d`, pytest with `tmp_path`, `go build` with the default cache | met, with one deviation: pytest is run as `pytest`, not `python3 -m pytest` (see open points). Covered by the opt-in test `headless agent run in the strict sandbox`. |

## Root cause analysis

The same kind of headless runs was used as for report 001 (`strict` sandbox,
logged-in profile). Inside the sandbox:

```text
TMPDIR=/tmp/claude-1000
mktemp -d                       -> /tmp/claude-1000/tmp.jEJKMtR1Vl
ls -ld /tmp /tmp/claude*        -> /tmp (read-only), /tmp/claude-1000, /tmp/claude-host-1000
mkdir -p /tmp/claude            -> Read-only file system   (expected: not a sandbox path)
go build                        -> read-only file system at ~/.cache/go-build   (before the fix)
```

The DT-2 transcript in the profile volume shows how the error came about.
First the agent tried `cd $TMPDIR && …` and `D=$(mktemp -d); …`. Both were
refused by the permission check (ticket 001), not by the sandbox. The agent
then made up the path `/tmp/claude/m`, which is not writable. Ticket 001
makes the `$TMPDIR` commands run, so the agent no longer needs such a
workaround.

## Changes

| File | Change |
|---|---|
| `defaults/claude/agent-settings.json` | `sandbox.filesystem.allowWrite`: `/home/agent/.cache`, `/home/agent/.local`, `/home/agent/go`, `/home/agent/.cargo`, `/home/agent/.npm`, `/home/agent/.m2`, `/home/agent/.gradle`. These cover the Go build and module cache (`GOPATH`), pip, uv, yarn, pnpm, `NPM_CONFIG_PREFIX`, `CARGO_HOME`, Maven and Gradle. |
| `scripts/entrypoint.sh` | New `create_sandbox_write_paths`. Before Claude Code starts, it creates every `allowWrite` path below `$HOME`, because the sandbox can only bind directories that exist. It does nothing with `FACTORY_AGENT_SANDBOX=off`. |
| `defaults/agent-instructions.md` | Section "Validate" now lists the writable places (`/workspace`, `$TMPDIR` via `mktemp -d`, the tool caches) and says not to hard-code paths below `/tmp`. |
| `README.md` | Lists what sandboxed commands can write and explains why `/tmp` and `~/.config` stay read-only. |
| `tests/smoke-test.sh` | The settings test checks that `~/.cache` is writable and that neither `~/.claude` nor `~/.config` is in `allowWrite`. The opt-in headless test runs `mktemp -d`, pytest with `tmp_path` and `go build` in the strict sandbox. |

## Security considerations

- `~/.claude` (the profile volume) is not in `allowWrite`. The managed
  `denyWrite` rules for the credential and config files still apply.
- **`~/.config` stays read-only on purpose.** Git reads
  `~/.config/git/config`, and Claude Code runs Git outside the sandbox. A
  sandboxed command that could write there could, for example, set
  `core.fsmonitor` and get code run outside the sandbox. Claude Code
  protects `.git/config` and shell rc files by itself, but not this file.
- `~/.local/bin`, `~/go/bin` and `~/.cargo/bin` are at the end of `PATH`,
  after the system directories. A file written there cannot shadow `git`
  or other system tools.
- The container and its home directory are removed after the run. Nothing
  written to the caches carries over to the next run.

## Verification

- Before the fix (headless, strict): `mktemp -d` worked, `mkdir /tmp/claude`
  failed with "read-only", `go build` failed because the build cache was
  read-only.
- After the fix (headless, strict): `go build` → `GO_BUILD_OK` with
  `GOCACHE=/home/agent/.cache/go-build`; pytest `tmp_path` → `1 passed`;
  `D=$(mktemp -d) && …` → `/tmp/claude-1000/tmp.…`.
- `IMAGE=factory-base-image:dev CLAUDE_PROFILE_VOLUME=<profile> bash tests/smoke-test.sh`:
  **6 passed, 0 failed**. Against `v0.0.3`, the headless test fails as expected.

## Open points

- **`python3 -m pytest` does not work** (`No module named pytest`), because
  pytest is installed with pipx as a separate command. The smoke test runs
  `pytest`. This fits ticket 003 (Python environment). Options there: a
  `python3-pytest` apt package, or an agent instruction to use `pytest`.
- **Only the Go cache was verified in practice.** npm, pnpm, cargo, Maven
  and Gradle were not run in the sandbox: their paths are allowed, but they
  also need network access to the registries on the allowlist.
- **Tools that write to `~/.config`** will fail in the sandbox. A command
  can set `XDG_CONFIG_HOME="$TMPDIR/config"` for such a tool. If such a case
  becomes common, a narrower `allowWrite` entry (one tool's subdirectory,
  never `~/.config/git`) is the next step.
