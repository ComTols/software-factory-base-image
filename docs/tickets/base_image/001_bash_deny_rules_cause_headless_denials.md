# Base image ticket · `Bash(git push …)` deny rules make the headless agent refuse ordinary commands

## Context

Real agent run of ticket DT-2 (2026-12-16, image `v0.0.3`, sandbox `strict`, 17 turns, success). Claude Code
reported `permissionDenials: 3`. All three were ordinary test commands that were refused before running:

```text
tool_result (isError): A variable in this command can't be checked before it runs
tool_result (isError): Quoted text in this command can't be checked before it runs
tool_result (isError): A variable in this command can't be checked before it runs
```

`defaults/claude/agent-settings.json` combines `defaultMode: acceptEdits` and `autoAllowBashIfSandboxed: true`
with the deny rules `Bash(git push *)` and `Bash(git push)`. Because of these deny rules, Claude Code must prove
that a command is not `git push`; commands with variables or quoted text cannot be proven, and in headless mode
there is nobody to ask, so they are denied. The agent wasted turns rewriting simple commands.

The deny rules add little: the agent phase has no Git credentials and the sandbox network allowlist does not
contain the Git host, so a push fails anyway. Publishing happens in the separate publish phase.

## Acceptance criteria

- [ ] Remove the `Bash(git push…)` deny rules (keep the protection through missing credentials and the network
      allowlist; document this), or replace them with a mechanism that does not block unparseable commands
      (e.g. a managed `PreToolUse` hook that inspects the final argv, or a `git` wrapper that refuses `push`).
- [ ] Smoke test: a headless agent run executes `X=1; echo "$X"` and a quoted `python3 -c "print('a b')"` without
      a permission denial, and `git push` still fails.
- [ ] README states which protection prevents pushes from the agent phase.
