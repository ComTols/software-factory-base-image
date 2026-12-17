# Base image ticket · Agent environment details noticed in the first real run

## Context

From the DT-2 run (2026-12-16):

1. The agent noted: "In dieser Umgebung gibt es nur `python3`, kein `python`-Kommando." Tickets and READMEs
   commonly say `python todo.py …`; the agent had to work around it and documented it as a limitation.
2. The ticket was written in German. The agent appended an English "## Implementation Notes" section to
   `/workspace/.factory/ticket.md`, which is written back into the Manager description (mixed languages).

## Acceptance criteria

- [ ] Provide `python` → `python3` (e.g. `python-is-python3`, pinned via the apt snapshot) and list it in `info`.
- [ ] `defaults/agent-instructions.md` tells the agent to write notes in `ticket.md` in the language of the
      ticket, and describes where notes belong (a dedicated section, not rewriting the requirements).
