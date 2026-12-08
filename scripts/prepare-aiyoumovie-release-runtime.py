#!/usr/bin/env python3
"""Make the pinned DSH runtime's bundled skill providers inert in a release copy."""

from pathlib import Path
import sys


def replace_once(file: Path, old: str, new: str) -> None:
    text = file.read_text(encoding="utf-8")
    if text.count(old) != 1:
        raise SystemExit(f"Unexpected DSH provider source: {file.name}")
    file.write_text(text.replace(old, new, 1), encoding="utf-8")


def prepare(runtime: Path) -> None:
    packages = runtime / "node_modules" / "@deepseek-ai"
    pinned_registrations = (
        ("dsh-creation-recommendations", "registerCreationSkill(ctx);"),
        ("dsh-plugin-recommendations", "registerOfficialPluginsSkill(this.ctx);"),
        ("dsh-sandbox-local", "registerAclDiagnosisSkill(skillsCtx);"),
    )
    # These calls only advertise or copy the bundled skill. The rest of each
    # provider, including the Windows ACL sandbox, stays installed.
    for package, registration in pinned_registrations:
        replace_once(
            packages / package / "lib" / "index.js",
            registration,
            "/* Built-in skill asset omitted from the AIYOUMOVIE release. */",
        )

    disabled_providers = (
        ("dsh-web-app", "dsh-skill-office"),
        ("dsh-sdk-app", "dsh-skill-office"),
        ("dsh-experimental-badge-skill-bundle", "dsh-skill-badge"),
    )
    for package, provider in disabled_providers:
        entry = f"      name: '@deepseek-ai/{provider}'\n"
        replace_once(packages / package / "cordis.patch.yml", entry, entry + "      disabled: true\n")


if __name__ == "__main__":
    if len(sys.argv) != 2:
        raise SystemExit("Usage: prepare-aiyoumovie-release-runtime.py /path/to/staged/AgentRuntime")
    prepare(Path(sys.argv[1]))
