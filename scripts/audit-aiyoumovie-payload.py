#!/usr/bin/env python3
"""Remove bundled project/Agent data and audit a staged AIYOUMOVIE installer payload."""

import argparse
import json
import os
from pathlib import Path
import plistlib
import re
import shutil
import sys


PRIVATE_LOCATIONS = {
    ".agents", ".claude", ".codex", ".config", ".cursor", ".dsh", ".local",
    ".mcp", ".ssh", ".aws", ".azure", ".git", ".npm", ".skills", "skills",
}
PRIVATE_APP_DATA = {
    "projects", "workbench", "workspace", "workspaces", "storages",
    "profiles", "userdata", "user data", "speechcache",
}
PRIVATE_FILES = {
    "keys.md", "secrets.json", "secrets.yml", "secrets.yaml",
    "api-keys.json", "api_keys.json", "apikeys.json", "credentials.json",
    "credentials.yml", "credentials.yaml", "auth.json", "token.json", "tokens.json",
    ".credentials.json", ".credentials.yml", ".credentials.yaml", ".netrc",
    ".npmrc", ".pypirc", ".git-credentials", ".mcp.json", "mcp.json",
    ".anonymous-user-id", "projectlibrary.json", "chatcards.json",
}
ARCHIVES = (".zip", ".tar", ".tgz", ".tar.gz", ".tar.xz", ".asar", ".asar.unpacked", ".7z", ".rar")
PRIVATE_SUFFIXES = (".room", ".cutplay", ".aiyoumovie", ".pfx", ".p12", ".key")
BUNDLED_SKILL_ASSETS = ("node_modules", "@deepseek-ai", "dsh-skill-badge", "assets")
# These are client API modules. Their contents are still scanned for assets and credentials.
SDK_CLIENT_LOCATIONS = (
    ("node_modules", "@anthropic-ai", "sdk", "resources", "beta", "skills"),
    ("node_modules", "@anthropic-ai", "sdk", "resources", "skills"),
    ("node_modules", "@anthropic-ai", "sdk", "src", "resources", "beta", "skills"),
    ("node_modules", "@anthropic-ai", "sdk", "src", "resources", "skills"),
    ("node_modules", "openai", "resources", "skills"),
    ("node_modules", "openai", "src", "resources", "skills"),
)
EXAMPLE_DOCS = {
    ("sso-oidc", "commands", "CreateTokenCommand.d.ts"),
    ("sts", "commands", "AssumeRoleCommand.d.ts"),
    ("sts", "commands", "AssumeRoleWithWebIdentityCommand.d.ts"),
}
EXAMPLE_PACKAGE = ("node_modules", "@aws-sdk", "nested-clients", "dist-types", "submodules")

# Recognizable literal credentials and private key material. Public endpoints,
# storage field names, environment lookups and generic documentation stay usable.
FORMATTED = (
    ((b"sk-",), re.compile(rb"(?<![\w-])sk-(?:(?:proj|svcacct|admin|live)-[\w-]{20,}|[a-fA-F0-9]{32}|[A-Za-z0-9]{40,})(?![\w-])")),
    ((b"ghp_", b"gho_", b"ghu_", b"ghs_", b"ghr_", b"github_pat_"), re.compile(rb"\b(?:gh[pousr]_[A-Za-z0-9]{36}|github_pat_[A-Za-z0-9_]{40,})(?!\w)")),
    ((b"AKIA",), re.compile(rb"\bAKIA[A-Z0-9]{16}\b")),
    ((b"xoxb-", b"xoxa-", b"xoxp-", b"xoxr-", b"xoxs-"), re.compile(rb"\bxox[baprs]-[0-9]{10,}-[0-9]{10,}-[A-Za-z0-9]{16,}\b")),
    ((b"-----BEGIN ",), re.compile(rb"-----BEGIN (?:RSA |EC |OPENSSH |ENCRYPTED )?PRIVATE KEY-----[ \t]*\r?\n[A-Za-z0-9+/]{40,}")),
)
FIELD_NAMES = (
    b"apikey", b"api-key", b"api_key", b"api key", b"openai_api_key", b"deepseek_api_key",
    b"authorization", b"clientsecret", b"client-secret", b"client_secret", b"client secret",
    b"accesstoken", b"access-token", b"access_token", b"access token",
)
ASSIGNMENT = re.compile(
    rb"(?i)\b(?:api[-_ ]?key|openai_api_key|deepseek_api_key|authorization|client[-_ ]?secret|access[-_ ]?token)"
    rb"[\x22\x27]?[ \t]*(?:=|:)[ \t]*[\x22\x27](?:Bearer[ \t]+)?[A-Za-z0-9_.=-]{24,}[\x22\x27]"
)
ENV_ASSIGNMENT = re.compile(
    rb"(?i)(?:^|\n)[ \t]*(?:export[ \t]+)?[\w]*_API_KEY[ \t]*=[ \t]*[A-Za-z0-9_.-]{24,}[ \t]*(?:\r?\n|$)"
)
BEARER = re.compile(rb"(?i)\bBearer[ \t]+[A-Za-z0-9_.-]{28,}(?=[\x22\x27]|\r?$)", re.MULTILINE)


def valid_payload(root):
    mac_info = root / "Contents/Info.plist"
    mac_exe = root / "Contents/MacOS/AIYOUMOVIE"
    if mac_info.is_file() and mac_exe.is_file():
        with mac_info.open("rb") as details:
            return plistlib.load(details).get("CFBundleIdentifier") == "com.aiyou.movie"
    win_info = root / "resources/app/package.json"
    if (root / "AIYOUMOVIE.exe").is_file() and win_info.is_file():
        return json.loads(win_info.read_text(encoding="utf-8")).get("name") == "aiyoumovie"
    return False


def matches_at_prefix(data, searchable, prefixes, pattern):
    for prefix in prefixes:
        start = 0
        while (index := searchable.find(prefix, start)) >= 0:
            if pattern.match(data, index):
                return True
            start = index + len(prefix)
    return False


def has_literal(data, text=True):
    if any(matches_at_prefix(data, data, prefixes, pattern) for prefixes, pattern in FORMATTED):
        return True
    if not text:
        return False
    lower = data.lower()
    return (matches_at_prefix(data, lower, FIELD_NAMES, ASSIGNMENT) or
            matches_at_prefix(data, lower, (b"bearer ", b"bearer\t"), BEARER) or
            b"_api_key" in lower and ENV_ASSIGNMENT.search(data) is not None)


def contains_sensitive_text(path):
    with path.open("rb") as stream:
        prefix = stream.read(4096)
        stream.seek(0)
        if prefix.startswith((b"\xff\xfe", b"\xfe\xff")) and path.stat().st_size <= 8 * 1024 * 1024:
            text = stream.read().decode("utf-16", errors="replace")
            return has_literal(text.encode("utf-8"))
        text = b"\0" not in prefix
        previous = b""
        while chunk := stream.read(2 * 1024 * 1024):
            data = previous + chunk
            if has_literal(data, text=text):
                return True
            previous = data[-4096:]
    return False


def display_path(root, path):
    relative = path.relative_to(root).as_posix()
    return "[redacted path]" if has_literal(relative.encode("utf-8")) else relative


def inventory(root):
    for base, directories, files in os.walk(root, followlinks=False):
        directory = Path(base)
        for name in sorted(directories + files):
            yield directory / name


def excluded(root, path):
    relative = path.relative_to(root)
    name = path.name.casefold()
    components = tuple(item.casefold() for item in relative.parts)
    if name == "skills" and any(components[-len(location):] == location for location in SDK_CLIENT_LOCATIONS):
        return False
    if name in PRIVATE_LOCATIONS or components[-4:] == BUNDLED_SKILL_ASSETS:
        return True
    if name in PRIVATE_APP_DATA and "node_modules" not in components:
        return True
    return (name in PRIVATE_FILES or name == ".env" or name.startswith(".env.") or
            name.startswith("session.v4.") or name.endswith(PRIVATE_SUFFIXES))


def prune(root):
    removals = set()
    examples = 0
    for path in inventory(root):
        if excluded(root, path):
            removals.add(path)
        elif path.name.casefold() == "skill.md":
            parent = path.parent
            # A Skill's bundled support files leave with the manifest. Keep the
            # root and runtime container directories if a manifest is misplaced.
            if (parent != root and not (parent / "package.json").exists() and
                parent.name.casefold() not in {"app", "assets", "contents", "resources", "agentruntime", "lib", "node_modules"}):
                removals.add(parent)
            else:
                removals.add(path)
        elif (path.parts[-8:-3] == EXAMPLE_PACKAGE and path.parts[-3:] in EXAMPLE_DOCS
              and not path.is_symlink() and path.is_file()):
            original = path.read_bytes()
            # The pinned AWS declarations include credential-shaped API examples
            # in JSDoc. Omit only the offending lines from the shipped examples.
            lines = original.splitlines(keepends=True)
            kept = [line for line in lines if not (line.lstrip().startswith(b"*") and has_literal(line))]
            if len(kept) != len(lines):
                path.write_bytes(b"".join(kept))
                examples += len(lines) - len(kept)
    count = 0
    for path in sorted(removals, key=lambda item: (len(item.parts), item.as_posix())):
        if path.is_symlink() or path.is_file():
            path.unlink()
        elif path.is_dir():
            shutil.rmtree(path)
        else:
            continue
        count += 1
    print(f"Removed {count} bundled Skill/data entries from the staged application.")
    if examples:
        print(f"Omitted {examples} credential-shaped examples from upstream documentation.")


def verify(root):
    findings = []
    files = 0
    for path in inventory(root):
        name = path.name.casefold()
        if excluded(root, path) or name == "skill.md":
            findings.append(("bundled Skill or private data", path))
        elif path.is_symlink():
            link = Path(os.readlink(path))
            if link.is_absolute() or not (path.parent / link).resolve().is_relative_to(root):
                findings.append(("symbolic link reaches outside the application", path))
        elif name.endswith(ARCHIVES):
            findings.append(("nested archive cannot be inventoried", path))
        elif path.is_file():
            files += 1
            if contains_sensitive_text(path):
                findings.append(("possible embedded credential", path))
    if findings:
        for reason, path in findings:
            print(f"{reason}: {display_path(root, path)}", file=sys.stderr)
        return False
    print(f"Verified {files} files: no bundled Skills, private configuration, or recognizable literal credentials.")
    return True


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("action", choices=("strip", "verify"))
    parser.add_argument("payload", type=Path)
    options = parser.parse_args()
    if options.payload.is_symlink() or not options.payload.is_dir():
        parser.error("The payload must be a staged application directory.")
    root = options.payload.resolve()
    if not valid_payload(root):
        parser.error("The directory is not an AIYOUMOVIE application payload.")
    if options.action == "strip":
        prune(root)
    return 0 if verify(root) else 1


if __name__ == "__main__":
    raise SystemExit(main())
