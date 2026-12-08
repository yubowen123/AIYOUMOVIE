#!/bin/bash
set -euo pipefail

root="$(cd -- "$(dirname -- "$0")" && pwd)"
node_version=26.13.1
archive="node-v${node_version}-darwin-arm64"
node_checksum=aec2514ea1ceb2ba52455e9ec65986f6749a06dd759e5db2a72e6889668c9735
dsh_version=0.2.3-alpha.3

if [[ "$(uname -s)" != Darwin || "$(uname -m)" != arm64 ]]; then
    echo "Preparing the AIYOUMOVIE runtime requires Apple Silicon macOS." >&2
    exit 1
fi

if ! command -v npm >/dev/null; then
    echo "npm is required to install the pinned DSH dependencies during the build." >&2
    exit 1
fi
npm_cli="$(command -v npm)"
work="$(mktemp -d "$root/.stage.XXXXXX")"

cleanup() {
    if [[ -d "$work/previous" && ! -d "$root/staged" ]]; then
        mv "$work/previous" "$root/staged"
    fi
    rm -rf "$work"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

bundle="$work/runtime"
mkdir -p "$bundle/bin" "$work/dsh-probe"
curl -fSL --retry 2 "https://nodejs.org/dist/v${node_version}/${archive}.tar.gz" -o "$work/node.tar.gz"
(cd "$work" && printf '%s  node.tar.gz\n' "$node_checksum" | shasum -a 256 -c -)
tar -xOf "$work/node.tar.gz" "$archive/bin/node" > "$bundle/bin/node"
chmod 755 "$bundle/bin/node"
tar -xOf "$work/node.tar.gz" "$archive/LICENSE" > "$bundle/Node-LICENSE"

cp "$root/package.json" "$root/package-lock.json" "$root/movie.patch.yml" \
    "$root/movie-web.patch.yml" "$root/movie-web.mjs" "$bundle/"
cp -R "$root/movie-skills" "$bundle/"
PATH="$bundle/bin:$PATH" "$npm_cli" --prefix "$bundle" ci --omit=dev --ignore-scripts \
    --no-audit --no-fund --registry=https://registry.npmjs.org/
actual="$(
    cd "$work/dsh-probe"
    env -i PATH="/usr/bin:/bin" HOME="$work/dsh-probe" DSH_HOME="$work/dsh-probe" \
        "$bundle/bin/node" "$bundle/node_modules/@deepseek-ai/dsh/lib/bin.js" --version
)"
if [[ "$actual" != "$dsh_version" ]]; then
    echo "Expected DSH $dsh_version, got $actual." >&2
    exit 1
fi
"$bundle/bin/node" "$root/install-dsh.cjs" --check "$bundle"

if [[ -d "$root/staged" ]]; then
    mv "$root/staged" "$work/previous"
fi
mv "$bundle" "$root/staged"
printf 'AIYOUMOVIE runtime staged with Node %s and DSH %s: %s\n' \
    "$node_version" "$dsh_version" "$root/staged"
