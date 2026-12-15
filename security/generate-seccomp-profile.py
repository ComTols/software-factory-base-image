#!/usr/bin/env python3
"""Generates security/seccomp-agent-sandbox.json.

The profile is Docker's default seccomp profile (moby/profiles, pinned commit
below) plus exactly one additional rule that allows the system calls needed
by bubblewrap to create unprivileged user, mount, PID and network namespaces:
clone, unshare, mount, umount2, pivot_root and setns.

No Linux capabilities are added and the container stays unprivileged; inside
a new user namespace these calls only affect that namespace. They do,
however, expose more kernel attack surface (user namespaces) to the
container's processes than Docker's default profile. See docs/security.md.

Usage:
  python3 security/generate-seccomp-profile.py            # download + write
  python3 security/generate-seccomp-profile.py --check    # verify committed file is up to date
"""

import json
import sys
import urllib.request
from pathlib import Path

MOBY_PROFILES_COMMIT = "8c7b0d245fcc96dcb12ded02e1c2a976933cda90"
SOURCE_URL = f"https://raw.githubusercontent.com/moby/profiles/{MOBY_PROFILES_COMMIT}/seccomp/default.json"
TARGET = Path(__file__).with_name("seccomp-agent-sandbox.json")
EXTRA_RULE = {
    "names": ["clone", "unshare", "mount", "umount2", "pivot_root", "setns"],
    "action": "SCMP_ACT_ALLOW",
    "comment": "software-factory: allow unprivileged user namespaces for the Claude Code bubblewrap sandbox",
}


def build(source: dict) -> str:
    profile = dict(source)
    profile["syscalls"] = list(source["syscalls"]) + [EXTRA_RULE]
    return json.dumps(profile, indent=2) + "\n"


def main() -> int:
    with urllib.request.urlopen(SOURCE_URL, timeout=60) as response:  # noqa: S310 - fixed https URL
        source = json.load(response)
    content = build(source)
    if "--check" in sys.argv[1:]:
        if TARGET.read_text(encoding="utf-8") != content:
            print(f"{TARGET} is out of date; regenerate it", file=sys.stderr)
            return 1
        print(f"{TARGET} is up to date")
        return 0
    TARGET.write_text(content, encoding="utf-8", newline="\n")
    print(f"wrote {TARGET}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
