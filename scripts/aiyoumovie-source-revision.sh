#!/bin/bash
set -euo pipefail

repo="$(cd -- "$1" && pwd -P)"
if ! root="$(git -C "$repo" rev-parse --show-toplevel 2>/dev/null)" ||
   [[ "$root" != "$repo" ]] ||
   ! revision="$(git -C "$repo" rev-parse --verify HEAD 2>/dev/null)"; then
    printf '%s\n' unversioned
    exit 0
fi

if [[ -n "$(git -C "$repo" status --porcelain=v1 --untracked-files=normal)" ]]; then
    revision="$revision-dirty"
fi
printf '%s\n' "$revision"
