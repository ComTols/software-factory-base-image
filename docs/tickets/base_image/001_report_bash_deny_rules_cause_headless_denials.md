# Report 001 – Headless agent refuses ordinary Bash commands

Ticket: `001_bash_deny_rules_cause_headless_denials.md` · Target: Base Image

## Result

A headless agent run in the `strict` sandbox now runs commands with
variables, quoted text and `$(...)` without a permission denial. `git push`
still fails.

The ticket's diagnosis was only partly right. Removing the
`Bash(git push …)` deny rules was necessary but not enough. Claude Code
2.1.345 refuses commands it cannot analyse even when there are no deny rules
at all. The fix is an explicit allow rule `permissions.allow: ["Bash"]` in
the agent settings. This is safe here because every Bash command must run in
the sandbox (`allowUnsandboxedCommands: false`, `failIfUnavailable: true`).

| Acceptance criterion | Status |
|---|---|
| Remove the `Bash(git push…)` deny rules; protection through missing credentials and the network allowlist, documented | met. The rules are removed. The README has a new section "Push protection" that lists the four protections. |
| Smoke test: headless run executes `X=1; echo "$X"` and a quoted `python3 -c "print('…')"` without a denial; `git push` still fails | met. New opt-in test `headless agent run in the strict sandbox` (needs `CLAUDE_PROFILE_VOLUME`). It also fails as expected against `v0.0.3` (3 denials). |
| README states which protection prevents pushes from the agent phase | met (README, "Push protection"). |

## Root cause analysis

The analysis used real headless runs (`agent -- -p … --output-format stream-json`)
with the logged-in profile volume from the E2E test, sandbox `strict`, and the
image's seccomp profile. The same command list was run against different
settings, which were bind-mounted over the image's files:

| Variant | `X=1; echo "$X"` | `D=$(mktemp -d) && cd "$D" …` | `cd repo && git push …` |
|---|---|---|---|
| Image before the change (`Bash(git push…)` deny rules) | denied: "requires approval" | – | denied by rule |
| Agent settings without any deny rule | denied: "requires approval" | denied: "Quoted text … can't be checked" | denied: "changes directory before running a version-control command" |
| Agent **and** managed settings without any deny rule | denied | denied | denied |
| **Final: `allow: ["Bash"]`, `Read`/`Edit` deny rules kept** | runs: `1` | runs | runs; fails with the dummy `pushurl`, exit 128 |

So `autoAllowBashIfSandboxed` does not cover commands that Claude Code's
parser classifies as "cannot be checked", nor its built-in safety checks
(e.g. `cd` followed by a Git command). In a headless run each of these
becomes an approval request that nobody answers, so it is denied. An
explicit allow rule settles them.

The DT-2 transcript in the profile volume confirms the pattern. The
refused commands were `cd $TMPDIR && …` and `D=$(mktemp -d); …`. The agent
then used `/tmp/claude/…` instead, which led to ticket 002.

## Changes

| File | Change |
|---|---|
| `defaults/claude/agent-settings.json` | `Bash(git push *)` and `Bash(git push)` removed from `permissions.deny`. `permissions.allow: ["Bash"]` added. The `Read`/`Edit` deny rules are kept. (The same file also gets `sandbox.filesystem.allowWrite`, see report 002.) |
| `scripts/entrypoint.sh` | With `FACTORY_AGENT_SANDBOX=off`, the `Bash` allow rule is removed again, so turning the sandbox off does not also allow all commands in advance. |
| `README.md` | New paragraph explaining the allow rule and why `autoAllowBashIfSandboxed` is not enough. New section "Push protection". The "Known limitations" entry on sandbox enforcement is updated with the result below. |
| `tests/smoke-test.sh` | New test `agent settings: no Bash deny rules, writable tool caches` (always runs, no login needed). New opt-in test `headless agent run in the strict sandbox`: asserts 0 permission denials, the outputs of `X=1; echo "X=$X"`, the quoted `python3 -c`, `mktemp -d`, pytest `tmp_path` and `go build`, and that `git push` exits non-zero. |

## Push protection after the change

None of these depend on Claude Code permission rules:

1. No credentials in the agent container. The entrypoint refuses secrets,
   `SSH_AUTH_SOCK` and credential-like environment variables. This is the
   primary protection.
2. The dummy `remote.origin.pushurl`. Verified: `git push origin HEAD`
   → `fatal: 'PUSH-DISABLED--…' does not appear to be a git repository`, exit 128.
3. The sandbox network allowlist. Verified: `git push https://example.com/… HEAD`,
   with a literal URL and through a variable, → `CONNECT tunnel failed, response 403`,
   sandbox violation `deny network-outbound example.com:443`.
4. Only the separate publish phase holds push credentials, and it pushes
   fast-forward only.

## Verification

- `IMAGE=factory-base-image:dev CLAUDE_PROFILE_VOLUME=<profile> bash tests/smoke-test.sh`:
  **6 passed, 0 failed**.
- Negative check, the same suite against `ghcr.io/comtols/software-factory-base-image:v0.0.3`:
  the two new tests fail (`Bash deny rules: expected 0, got 2`;
  `permission denials: expected 0, got 3`). The other 4 pass.
- The `Read` deny rules still apply to Bash: `wc -c ~/.claude/.credentials.json`
  and `F=…/.credentials.json; wc -c "$F"` are refused ("matches a deny rule for
  Read (source: enterprise managed settings)").
- Sandbox enforcement on its own: with **all** deny rules removed, a sandboxed
  `wc -c` of the credential file failed with `Permission denied`. The rules
  are therefore an extra layer and not the only protection.
- `bash -n` and `shellcheck` on the changed scripts: no findings except the
  existing info SC1091 (`source` path).

## Open points

- **The allow rule also skips Claude Code's own safety prompts** for Bash,
  for example the warning for `cd` followed by a Git command (untrusted
  hooks). In this setup those commands run in the sandbox like everything
  else, so the sandbox is the boundary. Do not change
  `allowUnsandboxedCommands` or `failIfUnavailable` while the allow rule is
  in place.
- **`FACTORY_AGENT_SANDBOX=off`** keeps its earlier behaviour: Bash commands
  that Claude Code cannot check are still denied in headless runs. This was
  not changed on purpose. If `off` is meant to be usable for real runs,
  that is a separate decision.
- **Claude Code version dependency.** The behaviour was observed with
  2.1.345. After a Claude Code update, the opt-in headless smoke test should
  be run again.
- The headless test uses the Claude quota of the profile volume and depends
  on the model running the commands as written. That is why it is opt-in and
  not part of CI.
