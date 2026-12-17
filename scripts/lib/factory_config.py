#!/usr/bin/python3 -I
"""Configuration validation and helper functions for Software Factory scripts.

This module is executed with the system Python interpreter in isolated mode
(``python3 -I``) so that environment variables and the current directory
cannot influence module resolution.

Sub-commands (all results are written to stdout as JSON):

  validate <initialization|post-job> <config-file>
      Validates a configuration file against its JSON Schema and the semantic
      rules below. On success prints the normalized configuration and exits 0.
      On failure prints {"valid": false, "errors": [...]} and exits 10.

  branch-name <ticket-id> <ticket-title>
      Prints {"branch": "<TICKET-ID>-<normalized-title>"}.

  copy-ticket <source> <destination>
      Copies a Markdown ticket file after validating that it is a regular,
      non-symlinked UTF-8 text file of bounded size.

  check-secret-file <path>
      Validates a secret file (regular file, no symlink, bounded size, single
      line of printable characters) without printing its content.

The module never prints secret file contents.
"""

from __future__ import annotations

import json
import os
import re
import stat
import subprocess
import sys
import unicodedata
from typing import Any

SCHEMA_DIR = "/opt/factory/schemas"

EXIT_SUCCESS = 0
EXIT_INTERNAL = 1
EXIT_INVALID_CONFIG = 10
EXIT_INVALID_TICKET_OUTPUT = 17

MAX_CONFIG_BYTES = 1024 * 1024
MAX_TICKET_BYTES = 2 * 1024 * 1024
MAX_SECRET_BYTES = 64 * 1024

SLUG_MAX_LENGTH = 60
BRANCH_MAX_LENGTH = 120

CONFIG_ROOT = "/run/factory/config/"
SECRETS_ROOT = "/run/factory/secrets/"
WORKSPACE_ROOT = "/workspace"
REPOSITORIES_ROOT = "/workspace/repositories"

NAME_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$")
TICKET_ID_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9_-]{0,31}$")
SAFE_PATH_RE = re.compile(r"^/[A-Za-z0-9._/-]+$")
HOST_RE = r"[A-Za-z0-9](?:[A-Za-z0-9-]{0,62})(?:\.[A-Za-z0-9](?:[A-Za-z0-9-]{0,62}))*"
URL_PATH_RE = r"[A-Za-z0-9._~-]+(?:/[A-Za-z0-9._~-]+)*"
HTTPS_URL_RE = re.compile(
    rf"^https://(?P<host>{HOST_RE})(?::(?P<port>[0-9]{{1,5}}))?/(?P<path>{URL_PATH_RE})$"
)
# Plain HTTP: only with the per-repository opt-in allowInsecureHttp (development gateways).
HTTP_URL_RE = re.compile(
    rf"^http://(?P<host>{HOST_RE})(?::(?P<port>[0-9]{{1,5}}))?/(?P<path>{URL_PATH_RE})$"
)
SSH_URL_RE = re.compile(
    rf"^ssh://(?:(?P<user>[A-Za-z0-9][A-Za-z0-9._-]{{0,63}})@)?(?P<host>{HOST_RE})"
    rf"(?::(?P<port>[0-9]{{1,5}}))?/(?P<path>{URL_PATH_RE})$"
)
SCP_URL_RE = re.compile(
    rf"^(?P<user>[A-Za-z0-9][A-Za-z0-9._-]{{0,63}})@(?P<host>{HOST_RE}):(?P<path>{URL_PATH_RE})$"
)
EMAIL_RE = re.compile(r"^[^\s<>@\"]+@[^\s<>@\"]+$")
SHA_RE = re.compile(r"^(?:[0-9a-f]{40}|[0-9a-f]{64})$")
CONTROL_RE = re.compile(r"[\x00-\x1f\x7f]")


class ConfigError(Exception):
    """Raised for invalid configuration content."""


def emit(document: Any) -> None:
    sys.stdout.write(json.dumps(document, indent=2, sort_keys=False))
    sys.stdout.write("\n")


def fail(errors: list[str], code: int = EXIT_INVALID_CONFIG) -> None:
    emit({"valid": False, "errors": errors})
    sys.exit(code)


# ---------------------------------------------------------------------------
# Loading
# ---------------------------------------------------------------------------

def _reject_duplicate_keys(pairs: list[tuple[str, Any]]) -> dict[str, Any]:
    result: dict[str, Any] = {}
    for key, value in pairs:
        if key in result:
            raise ConfigError(f"duplicate JSON object key: {key!r}")
        result[key] = value
    return result


def _reject_constants(value: str) -> Any:
    raise ConfigError(f"unsupported JSON constant: {value}")


def open_regular_file(path: str, max_bytes: int, what: str) -> bytes:
    """Reads a regular file without following a final symbolic link."""
    try:
        fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_CLOEXEC | os.O_NOCTTY | os.O_NONBLOCK)
    except FileNotFoundError:
        raise ConfigError(f"{what} does not exist: {path}") from None
    except OSError as exc:
        if exc.errno == 40:  # ELOOP: the path is a symbolic link
            raise ConfigError(f"{what} must not be a symbolic link: {path}") from None
        raise ConfigError(f"{what} cannot be opened: {path}: {exc.strerror}") from None
    try:
        info = os.fstat(fd)
        if not stat.S_ISREG(info.st_mode):
            raise ConfigError(f"{what} is not a regular file: {path}")
        if info.st_size > max_bytes:
            raise ConfigError(f"{what} exceeds the size limit of {max_bytes} bytes: {path}")
        chunks = []
        remaining = max_bytes + 1
        while remaining > 0:
            chunk = os.read(fd, min(65536, remaining))
            if not chunk:
                break
            chunks.append(chunk)
            remaining -= len(chunk)
        data = b"".join(chunks)
        if len(data) > max_bytes:
            raise ConfigError(f"{what} exceeds the size limit of {max_bytes} bytes: {path}")
        return data
    finally:
        os.close(fd)


def load_json_file(path: str) -> Any:
    data = open_regular_file(path, MAX_CONFIG_BYTES, "configuration file")
    try:
        text = data.decode("utf-8")
    except UnicodeDecodeError:
        raise ConfigError("configuration file is not valid UTF-8") from None
    try:
        return json.loads(text, object_pairs_hook=_reject_duplicate_keys, parse_constant=_reject_constants)
    except json.JSONDecodeError as exc:
        raise ConfigError(f"configuration file is not valid JSON: {exc.msg} (line {exc.lineno}, column {exc.colno})") from None


def schema_errors(document: Any, schema_name: str) -> list[str]:
    import jsonschema  # system package python3-jsonschema

    # Preload every schema so that cross-file "$ref"s resolve locally and are
    # never fetched over the network.
    store: dict[str, Any] = {}
    for entry in sorted(os.listdir(SCHEMA_DIR)):
        if entry.endswith(".schema.json"):
            with open(os.path.join(SCHEMA_DIR, entry), encoding="utf-8") as handle:
                loaded = json.load(handle)
            store[loaded["$id"]] = loaded
    schema = next(s for s in store.values() if s["$id"].endswith("/" + schema_name))
    validator_cls = jsonschema.validators.validator_for(schema)
    validator_cls.check_schema(schema)

    def refuse_remote(uri: str) -> Any:
        raise ConfigError(f"schema reference cannot be resolved locally: {uri}")

    resolver = jsonschema.RefResolver.from_schema(schema, store=store, handlers={"http": refuse_remote, "https": refuse_remote})
    validator = validator_cls(schema, resolver=resolver)
    errors = []
    for error in sorted(validator.iter_errors(document), key=lambda e: [str(p) for p in e.absolute_path]):
        if error.context:
            # oneOf/anyOf: report the most relevant sub-error instead of a generic message.
            error = jsonschema.exceptions.best_match(error.context) or error
        location = "/".join(str(part) for part in error.absolute_path) or "(root)"
        message = error.message
        # Never echo potentially large or sensitive instance values verbatim.
        if len(message) > 300:
            message = message[:300] + "..."
        errors.append(f"schema: {location}: {message}")
    return errors


# ---------------------------------------------------------------------------
# Semantic validation helpers
# ---------------------------------------------------------------------------

def check_text(value: str, field: str, max_length: int, errors: list[str]) -> None:
    if not value.strip():
        errors.append(f"{field}: must not be empty")
    if len(value) > max_length:
        errors.append(f"{field}: must not exceed {max_length} characters")
    if CONTROL_RE.search(value):
        errors.append(f"{field}: must not contain control characters")


def check_path_under(path: str, roots: tuple[str, ...], field: str, errors: list[str]) -> None:
    if not SAFE_PATH_RE.match(path):
        errors.append(f"{field}: must be an absolute path consisting of [A-Za-z0-9._/-]")
        return
    parts = path.split("/")
    if any(part in ("", ".", "..") for part in parts[1:]):
        errors.append(f"{field}: must be a normalized path without empty, '.' or '..' segments")
        return
    if not any(path.startswith(root) and len(path) > len(root) for root in roots):
        errors.append(f"{field}: must be located below {' or '.join(roots)}")


def check_ref_name(name: str, field: str, errors: list[str]) -> None:
    """Validates a branch name with conservative rules and `git check-ref-format`."""
    if len(name) > BRANCH_MAX_LENGTH:
        errors.append(f"{field}: must not exceed {BRANCH_MAX_LENGTH} characters")
        return
    if not re.match(r"^[A-Za-z0-9][A-Za-z0-9._/-]*$", name):
        errors.append(f"{field}: must start with an alphanumeric character and contain only [A-Za-z0-9._/-]")
        return
    bad = (
        ".." in name
        or "//" in name
        or name.endswith(("/", ".", ".lock"))
        or "/." in name
        or ".lock/" in name
        or name == "HEAD"
        or name.startswith("refs/")
    )
    if bad:
        errors.append(f"{field}: is not a valid branch name")
        return
    result = subprocess.run(
        ["git", "check-ref-format", "--branch", name],
        stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
        env={"PATH": "/usr/bin:/bin", "GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": "/dev/null", "HOME": "/nonexistent"},
        check=False,
    )
    if result.returncode != 0:
        errors.append(f"{field}: is rejected by git check-ref-format")


def slugify(title: str) -> str:
    """Normalizes a ticket title into a lowercase, Git-compatible slug.

    Deterministic and locale independent: Unicode is decomposed (NFKD), a small
    set of common ligatures/umlauts is transliterated, all remaining non
    [a-z0-9] characters become separators, repeated separators collapse, and
    the result is truncated at a word boundary where possible.
    """
    replacements = {"ä": "ae", "ö": "oe", "ü": "ue", "Ä": "ae", "Ö": "oe", "Ü": "ue", "ß": "ss",
                    "æ": "ae", "Æ": "ae", "ø": "o", "Ø": "o", "œ": "oe", "Œ": "oe", "ł": "l", "Ł": "l",
                    "đ": "d", "Đ": "d", "þ": "th", "Þ": "th"}
    text = "".join(replacements.get(ch, ch) for ch in title)
    text = unicodedata.normalize("NFKD", text).encode("ascii", "ignore").decode("ascii").lower()
    text = re.sub(r"[^a-z0-9]+", "-", text).strip("-")
    if len(text) > SLUG_MAX_LENGTH:
        cut = text[:SLUG_MAX_LENGTH]
        if text[SLUG_MAX_LENGTH] != "-" and "-" in cut:
            cut = cut[: cut.rfind("-")]
        text = cut.strip("-")
    return text


def derive_branch(ticket_id: str, title: str) -> str:
    slug = slugify(title)
    return f"{ticket_id}-{slug}" if slug else ticket_id


def parse_remote_url(url: str, auth_type: str, field: str, errors: list[str],
                     allow_insecure_http: bool = False) -> dict[str, Any] | None:
    if CONTROL_RE.search(url) or " " in url:
        errors.append(f"{field}: must not contain whitespace or control characters")
        return None
    if auth_type in ("none", "https_token"):
        if allow_insecure_http:
            protocol, match = "http", HTTP_URL_RE.match(url)
            if not match:
                errors.append(
                    f"{field}: must be an http:// URL without embedded credentials, query or fragment "
                    f"(allowInsecureHttp is set; use it only for plain-HTTP development remotes)"
                )
                return None
        else:
            protocol, match = "https", HTTPS_URL_RE.match(url)
            if not match:
                hint = " (plain http:// requires allowInsecureHttp)" if url.startswith("http://") else ""
                errors.append(
                    f"{field}: must be an https:// URL without embedded credentials, query or fragment "
                    f"(required for authentication type '{auth_type}'){hint}"
                )
                return None
        port = match.group("port")
        host = match.group("host").lower()
        if port is not None and not 1 <= int(port) <= 65535:
            errors.append(f"{field}: invalid port")
            return None
        path = match.group("path")
        if any(segment in (".", "..") for segment in path.split("/")):
            errors.append(f"{field}: must not contain '.' or '..' path segments")
            return None
        return {"protocol": protocol, "host": host, "port": int(port) if port else None,
                "credentialHost": f"{host}:{port}" if port else host, "path": path}
    if auth_type == "ssh":
        match = SSH_URL_RE.match(url) or SCP_URL_RE.match(url)
        if not match:
            errors.append(f"{field}: must be an ssh:// or user@host:path URL (required for authentication type 'ssh')")
            return None
        groups = match.groupdict()
        path = groups["path"]
        if any(segment in (".", "..") for segment in path.split("/")):
            errors.append(f"{field}: must not contain '.' or '..' path segments")
            return None
        port = groups.get("port")
        if port is not None and not 1 <= int(port) <= 65535:
            errors.append(f"{field}: invalid port")
            return None
        return {"protocol": "ssh", "host": groups["host"].lower(), "port": int(port) if port else None,
                "user": groups.get("user"), "path": path}
    errors.append(f"{field}: unsupported authentication type '{auth_type}'")
    return None


def check_authentication(auth: dict[str, Any], field: str, errors: list[str]) -> None:
    auth_type = auth.get("type")
    if auth_type == "https_token":
        check_path_under(auth["secretFile"], (SECRETS_ROOT,), f"{field}/secretFile", errors)
    elif auth_type == "ssh":
        check_path_under(auth["privateKeyFile"], (SECRETS_ROOT,), f"{field}/privateKeyFile", errors)
        check_path_under(auth["knownHostsFile"], (CONFIG_ROOT, SECRETS_ROOT), f"{field}/knownHostsFile", errors)


def check_repositories(repositories: list[dict[str, Any]], errors: list[str], *, with_remote: bool) -> None:
    seen_ids: set[str] = set()
    seen_names: set[str] = set()
    for index, repo in enumerate(repositories):
        field = f"repositories/{index}"
        repo_id = repo["id"]
        name = repo["name"]
        if repo_id in seen_ids:
            errors.append(f"{field}/id: duplicate repository id '{repo_id}'")
        seen_ids.add(repo_id)
        if not NAME_RE.match(name) or name in (".", ".."):
            errors.append(f"{field}/name: must match {NAME_RE.pattern}")
        elif name.lower() in seen_names:
            errors.append(f"{field}/name: duplicate repository destination '{name}' (names are compared case-insensitively)")
        seen_names.add(name.lower())
        if "baseBranch" in repo:
            check_ref_name(repo["baseBranch"], f"{field}/baseBranch", errors)
        if with_remote:
            auth = repo["authentication"]
            insecure = repo.get("allowInsecureHttp", False) is True
            if insecure and auth["type"] == "ssh":
                errors.append(f"{field}/allowInsecureHttp: only applicable to http:// repositories")
            remote = parse_remote_url(repo["url"], auth["type"], f"{field}/url", errors,
                                      allow_insecure_http=insecure and auth["type"] != "ssh")
            if remote is not None:
                repo["remote"] = remote
            check_authentication(auth, f"{field}/authentication", errors)
            if "tlsCaFile" in repo:
                if auth["type"] == "ssh":
                    errors.append(f"{field}/tlsCaFile: only applicable to https:// repositories")
                if insecure:
                    errors.append(f"{field}/tlsCaFile: must not be combined with allowInsecureHttp")
                check_path_under(repo["tlsCaFile"], (CONFIG_ROOT, SECRETS_ROOT), f"{field}/tlsCaFile", errors)
            repo["allowInsecureHttp"] = insecure
        repo["path"] = f"{REPOSITORIES_ROOT}/{name}"


# ---------------------------------------------------------------------------
# Validation entry points
# ---------------------------------------------------------------------------

def validate_initialization(config: dict[str, Any]) -> list[str]:
    errors: list[str] = []
    ticket = config["ticket"]
    if not TICKET_ID_RE.match(ticket["id"]):
        errors.append(f"ticket/id: must match {TICKET_ID_RE.pattern}")
    check_text(ticket["title"], "ticket/title", 300, errors)
    if "branch" in ticket:
        check_ref_name(ticket["branch"], "ticket/branch", errors)
        ticket["branchSource"] = "explicit"
    elif not errors:
        ticket["branch"] = derive_branch(ticket["id"], ticket["title"])
        ticket["branchSource"] = "derived"
        check_ref_name(ticket["branch"], "ticket/branch (derived)", errors)
    if "descriptionFile" in ticket:
        check_path_under(ticket["descriptionFile"], (CONFIG_ROOT,), "ticket/descriptionFile", errors)
    check_git_identity(config["git"], errors)
    check_repositories(config["repositories"], errors, with_remote=True)
    return errors


def check_git_identity(git: dict[str, Any], errors: list[str]) -> None:
    check_text(git["authorName"], "git/authorName", 200, errors)
    if not EMAIL_RE.match(git["authorEmail"]) or len(git["authorEmail"]) > 254:
        errors.append("git/authorEmail: must be a plain e-mail address")


def validate_post_job(config: dict[str, Any]) -> list[str]:
    errors: list[str] = []
    if not TICKET_ID_RE.match(config["ticketId"]):
        errors.append(f"ticketId: must match {TICKET_ID_RE.pattern}")
    check_ref_name(config["branch"], "branch", errors)
    phase = config["phase"]
    for index, repo in enumerate(config["repositories"]):
        for key in ("expectedInitialCommit", "expectedFinalCommit"):
            if key in repo and not SHA_RE.match(repo[key]):
                errors.append(f"repositories/{index}/{key}: must be a full lowercase hexadecimal commit id")
    if phase == "export":
        check_git_identity(config["git"], errors)
        message = config.get("commitMessage", f"chore({config['ticketId']}): finalize agent run")
        check_text(message.replace("\n", " "), "commitMessage", 2000, errors)
        config["commitMessage"] = message
        config.setdefault("exportTicket", True)
        check_repositories(config["repositories"], errors, with_remote=False)
    else:
        check_repositories(config["repositories"], errors, with_remote=True)
    return errors


def cmd_validate(kind: str, path: str) -> None:
    schema = {"initialization": "initialization.schema.json", "post-job": "post-job.schema.json"}.get(kind)
    if schema is None:
        fail([f"unknown configuration kind: {kind}"])
    try:
        config = load_json_file(path)
    except ConfigError as exc:
        fail([str(exc)])
    errors = schema_errors(config, schema)
    if errors:
        fail(errors)
    semantic = validate_initialization(config) if kind == "initialization" else validate_post_job(config)
    if semantic:
        fail(semantic)
    emit(config)


def cmd_branch_name(ticket_id: str, title: str) -> None:
    errors: list[str] = []
    if not TICKET_ID_RE.match(ticket_id):
        errors.append(f"ticket id: must match {TICKET_ID_RE.pattern}")
    check_text(title, "ticket title", 300, errors)
    if errors:
        fail(errors)
    branch = derive_branch(ticket_id, title)
    check_ref_name(branch, "branch", errors)
    if errors:
        fail(errors)
    emit({"branch": branch})


def cmd_copy_ticket(source: str, destination: str) -> None:
    try:
        data = open_regular_file(source, MAX_TICKET_BYTES, "ticket file")
        if b"\x00" in data:
            raise ConfigError("ticket file contains NUL bytes and is not a text file")
        try:
            data.decode("utf-8")
        except UnicodeDecodeError:
            raise ConfigError("ticket file is not valid UTF-8") from None
        flags = os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW | os.O_CLOEXEC
        try:
            fd = os.open(destination, flags, 0o644)
        except FileExistsError:
            raise ConfigError(f"ticket destination already exists: {destination}") from None
        with os.fdopen(fd, "wb") as handle:
            handle.write(data)
    except ConfigError as exc:
        fail([str(exc)], EXIT_INVALID_TICKET_OUTPUT)
    emit({"valid": True, "bytes": len(data)})


def cmd_check_secret_file(path: str) -> None:
    try:
        data = open_regular_file(path, MAX_SECRET_BYTES, "secret file")
    except ConfigError as exc:
        fail([str(exc)])
    text = data.decode("utf-8", errors="replace").rstrip("\r\n")
    if not text:
        fail([f"secret file is empty: {path}"])
    if any(ch in text for ch in "\r\n") or CONTROL_RE.search(text) or " " in text:
        fail([f"secret file must contain a single token without whitespace or control characters: {path}"])
    emit({"valid": True})


def main(argv: list[str]) -> None:
    if len(argv) == 3 and argv[0] == "validate":
        cmd_validate(argv[1], argv[2])
    elif len(argv) == 3 and argv[0] == "branch-name":
        cmd_branch_name(argv[1], argv[2])
    elif len(argv) == 3 and argv[0] == "copy-ticket":
        cmd_copy_ticket(argv[1], argv[2])
    elif len(argv) == 2 and argv[0] == "check-secret-file":
        cmd_check_secret_file(argv[1])
    else:
        fail(["usage: factory_config.py validate <kind> <file> | branch-name <id> <title> | "
              "copy-ticket <src> <dst> | check-secret-file <file>"])


if __name__ == "__main__":
    try:
        main(sys.argv[1:])
    except SystemExit:
        raise
    except Exception as exc:  # pragma: no cover - defensive
        emit({"valid": False, "errors": [f"internal validator error: {type(exc).__name__}"]})
        sys.exit(EXIT_INTERNAL)
