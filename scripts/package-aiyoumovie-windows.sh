#!/usr/bin/env bash
set -euo pipefail

repo="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
cache="$repo/dist/.windows-cache"
output=""
prepare_only=false
stage_only=false

while [[ $# -gt 0 ]]; do
    case "$1" in
        --output) output="${2:?Missing --output path}"; shift 2 ;;
        --prepare) prepare_only=true; shift ;;
        --stage-only) stage_only=true; shift ;;
        -h|--help)
            echo 'Usage: scripts/package-aiyoumovie-windows.sh [--output /path/setup.exe] [--prepare | --stage-only]'
            exit 0 ;;
        *) printf 'Unknown option: %s\n' "$1" >&2; exit 2 ;;
    esac
done

for tool in node npm curl shasum unzip python3; do
    command -v "$tool" >/dev/null
done
seven="$(command -v 7zz || command -v 7z)"
mkdir -p "$cache"

verify_sha() {
    local checksum="$1" file="$2"
    (cd "$(dirname -- "$file")" && printf '%s  %s\n' "$checksum" "$(basename -- "$file")" | shasum -a 256 -c -)
}

download() {
    local file="$cache/$1" checksum="$2" url="$3"
    if [[ -s "$file" ]] && verify_sha "$checksum" "$file"; then return; fi
    curl --fail --location --silent --show-error --retry 2 --connect-timeout 20 --max-time 1200 \
        --continue-at - "$url" --output "$file.download"
    verify_sha "$checksum" "$file.download"
    mv -f -- "$file.download" "$file"
}

electron_version=45.5.0
electron="electron-v$electron_version-win32-x64.zip"
electron_sha=20155c8b8aa5b1f575f3757bdf21490e0bac2f19a65a26ce9ba99bcf9f2c69bd
node_version=26.13.1
node_sha=e2edda75bfb089654705cf65a13b58933bfd5f57148e8ebda916f58a2474f1f7
ffmpeg_version=9.1
ffmpeg="ffmpeg-$ffmpeg_version-essentials_build"
ffmpeg_sha=835b9a733445ba7a56a37a26cf7bde84e2f3ce7da2a8ec984276bb2abb1b922c
font_commit=523d033d6cb47f4a80c58a35753646f5c3608a78
font=NotoSansCJKsc-Regular.otf
font_sha=2c76254f6fc379fddfce0a7e84fb5385bb135d3e399294f6eeb6680d0365b74b
font_license_sha=6a73f9541c2de74158c0e7cf6b0a58ef774f5a780bf191f2d7ec9cc53efe2bf2
dsh_version=0.2.3-alpha.3

download "$electron" "$electron_sha" "https://github.com/electron/electron/releases/download/v$electron_version/$electron"
download "$ffmpeg.7z" "$ffmpeg_sha" "https://github.com/GyanD/codexffmpeg/releases/download/$ffmpeg_version/$ffmpeg.7z"
font_source="https://raw.githubusercontent.com/notofonts/noto-cjk/$font_commit"
download "$font" "$font_sha" "$font_source/Sans/OTF/SimplifiedChinese/$font"
download 'Noto-OFL.txt' "$font_license_sha" "$font_source/LICENSE"

source "$repo/scripts/package-aiyoumovie-windows-speech.sh"
prepare_speech

resedit="$cache/resedit"
mkdir -p "$resedit"
cp "$repo/scripts/package-aiyoumovie-windows-tools.json" "$resedit/package.json"
cp "$repo/scripts/package-aiyoumovie-windows-tools.lock.json" "$resedit/package-lock.json"
if [[ ! -f "$resedit/node_modules/resedit/package.json" ]]; then
    npm --prefix "$resedit" ci --ignore-scripts --bin-links=false --no-audit --no-fund --registry=https://registry.npmjs.org/
fi

if "$prepare_only"; then
    printf 'Verified Windows x64 build dependencies in %s\n' "$cache"
    exit
fi

nsis="${MAKENSIS:-}"
if [[ -z "$nsis" ]]; then nsis="$(command -v makensis || true)"; fi
if [[ -z "$nsis" && "$(uname -s)-$(uname -m)" == Darwin-arm64 ]]; then
    nsis_home="$cache/nsis/makensis/3.13"
    if [[ ! -x "$nsis_home/bin/makensis" ]]; then
        HOMEBREW_NO_AUTO_UPDATE=1 brew fetch --force-bottle makensis
        bottle="$(HOMEBREW_NO_AUTO_UPDATE=1 brew --cache makensis)"
        verify_sha e7c507dc02c50a630db44948fc68ff4dea7c2bae64592d96d134952c2624ddc1 "$bottle"
        mkdir -p "$cache/nsis"
        tar -xzf "$bottle" -C "$cache/nsis"
    fi
    export NSISDIR="$nsis_home/share/nsis"
    nsis="$nsis_home/bin/makensis"
fi
if [[ -z "$nsis" ]] && ! "$stage_only"; then
    echo 'Install native NSIS or point MAKENSIS at the compiler.' >&2
    exit 1
fi

version="$(node -p 'require(process.argv[1]).version' "$repo/Windows/package.json")"
if [[ ! "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    echo "Unexpected app version: $version" >&2
    exit 1
fi
source_revision="$(bash "$repo/scripts/aiyoumovie-source-revision.sh" "$repo")"
default_output="$repo/../AIYOUMOVIE-$version-windows-x64-setup.exe"
output="${output:-$default_output}"
if [[ "$output" != *.exe || -d "$output" || -L "$output" ]]; then
    echo "Choose a regular .exe output path." >&2
    exit 2
fi
mkdir -p "$(dirname -- "$output")"
output="$(cd -- "$(dirname -- "$output")" && pwd -P)/$(basename -- "$output")"
work="$(mktemp -d "$cache/.stage.XXXXXX")"
candidate=""
preserve_stage=false
cleanup() {
    if ! "$preserve_stage"; then python3 -c 'import shutil,sys; shutil.rmtree(sys.argv[1])' "$work"; fi
    if [[ -n "$candidate" && -f "$candidate" ]]; then unlink "$candidate"; fi
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

payload="$work/payload"
mkdir -p "$payload"
unzip -q "$cache/$electron" -d "$payload"
mv "$payload/electron.exe" "$payload/AIYOUMOVIE.exe"
mv "$payload/electron_wer.dll" "$payload/AIYOUMOVIE_wer.dll"
if [[ -f "$payload/resources/default_app.asar" ]]; then unlink "$payload/resources/default_app.asar"; fi

setup="$payload/resources/AgentSetup"
mkdir -p "$setup"
cp "$repo/AgentRuntime/"{install-dsh.cjs,package.json,package-lock.json,movie.patch.yml,movie-web.patch.yml,movie-web.mjs} "$setup/"
cp -R "$repo/AgentRuntime/movie-skills" "$setup/"
cp "$repo/Editroom/Resources/AudioCatalog.json" "$payload/resources/"
cp "$repo/Editroom/Resources/ActivationSigningPublicKey.txt" "$payload/resources/"

media="$payload/resources/ffmpeg"
mkdir -p "$media/fonts"
"$seven" x -bd -bso0 "-o$work/ffmpeg" "$cache/$ffmpeg.7z" \
    "$ffmpeg/bin/ffmpeg.exe" "$ffmpeg/bin/ffprobe.exe" "$ffmpeg/LICENSE" "$ffmpeg/README.txt"
ffmpeg_unpacked="$work/ffmpeg/$ffmpeg"
mv "$ffmpeg_unpacked/bin/ffmpeg.exe" "$ffmpeg_unpacked/bin/ffprobe.exe" \
    "$ffmpeg_unpacked/LICENSE" "$ffmpeg_unpacked/README.txt" "$media/"
cp "$cache/$font" "$cache/Noto-OFL.txt" "$media/fonts/"

speech="$payload/resources/Speech"
mkdir -p "$speech"
cp "$speech_engine/whisper-cli.exe" "$speech_engine/"*LICENSE.txt "$speech/"
cp "$cache/WhisperModel-LICENSE.txt" "$speech/"
cp "$repo/LICENSE" "$payload/resources/AIYOUMOVIE-LICENSE.txt"
printf '{"version":"%s","platform":"windows-x64","sourceRevision":"%s"}\n' \
    "$version" "$source_revision" > "$payload/resources/BUILD-INFO.json"
cat > "$payload/resources/THIRD-PARTY-NOTICES.txt" <<EOF
AIYOUMOVIE $version (Windows x64)

Electron $electron_version: https://github.com/electron/electron/releases/tag/v$electron_version
Official archive SHA-256: $electron_sha
See LICENSE and LICENSES.chromium.html in the application directory.

Optional Agent component, downloaded after installation:
Node.js $node_version: https://nodejs.org/dist/v$node_version/
Official archive SHA-256: $node_sha
See Node-LICENSE in the downloaded runtime.

DeepSeek Harness $dsh_version: https://github.com/deepseek-ai/deepseek-harness/releases/tag/dsh-v$dsh_version
See AgentSetup/package-lock.json and licenses in the downloaded runtime's node_modules.

Standalone FFmpeg and FFprobe $ffmpeg_version (Gyan Essentials):
https://github.com/GyanD/codexffmpeg/releases/tag/$ffmpeg_version
Archive SHA-256: $ffmpeg_sha
Source: https://github.com/FFmpeg/FFmpeg/tree/n$ffmpeg_version
See ffmpeg/LICENSE and ffmpeg/README.txt for the bundled build and its license.

Noto Sans CJK SC Regular (SIL Open Font License 1.1):
https://github.com/notofonts/noto-cjk/tree/$font_commit
See ffmpeg/fonts/Noto-OFL.txt.

Offline speech recognition: whisper.cpp $whisper_version (MIT):
https://github.com/ggml-org/whisper.cpp/tree/$whisper_commit
Source archive SHA-256: $whisper_source_sha
CPU x64 build with Zig $zig_version, static MinGW/LLVM support libraries,
and a Windows UTF-16 file-path adaptation in package-aiyoumovie-windows-speech.patch.
Multilingual OpenAI Whisper base model, downloaded at first use, GGML q5_1 conversion (MIT):
https://huggingface.co/ggerganov/whisper.cpp/blob/$whisper_model_commit/$whisper_model
Model SHA-256: $whisper_model_sha
See Speech/*LICENSE.txt.

AIYOUMOVIE includes code from Editroom (MIT):
https://github.com/robbietilton/Editroom
See AIYOUMOVIE-LICENSE.txt.
EOF

icon="$payload/AIYOUMOVIE.ico"
mkdir "$work/icon"
for size in 16 32 48 64 128 256; do
    sips -z "$size" "$size" "$repo/Editroom/Resources/AIYOUBrandMark.png" --out "$work/icon/$size.png" >/dev/null
done
python3 - "$work/icon" "$icon" <<'PY'
from pathlib import Path
from struct import pack
from sys import argv

sizes = (16, 32, 48, 64, 128, 256)
pngs = [(Path(argv[1]) / f'{size}.png').read_bytes() for size in sizes]
offset = 6 + 16 * len(sizes)
with Path(argv[2]).open('wb') as out:
    out.write(pack('<HHH', 0, 1, len(sizes)))
    for size, png in zip(sizes, pngs):
        out.write(pack('<BBBBHHII', size % 256, size % 256, 0, 0, 1, 32, len(png), offset))
        offset += len(png)
    for png in pngs:
        out.write(png)
PY
node "$repo/scripts/package-aiyoumovie-windows-stage.cjs" "$repo" "$payload" "$resedit" "$version"
app="$payload/resources/app"
cp "$repo/Windows/package-lock.json" "$app/"
touch "$work/npm-user.config" "$work/npm-global.config"
npm --prefix "$app" ci --omit=dev --ignore-scripts --bin-links=false --no-audit --no-fund \
    --registry=https://registry.npmjs.org/ --userconfig="$work/npm-user.config" --globalconfig="$work/npm-global.config"
node -e 'require("node:module").createRequire(process.argv[1])("yauzl")' "$app/package.json"
python3 "$repo/scripts/audit-aiyoumovie-payload.py" strip "$payload"
python3 - "$payload" <<'PY_MANIFEST'
from pathlib import Path
import sys

root = Path(sys.argv[1])
name = "install-files.ini"
files = [item.relative_to(root) for item in root.rglob("*") if item.is_file()]
entries = [name, *(str(item).replace("/", chr(92)) for item in sorted(files))]
(root / name).write_bytes(("[Files]\r\n" + "".join(f"{item}=1\r\n" for item in entries)).encode("utf-16"))
PY_MANIFEST
node --check "$setup/install-dsh.cjs"
node -e 'const p = require(process.argv[1]); if (p.dependencies["@deepseek-ai/dsh"] !== process.argv[2]) process.exit(1)' \
    "$setup/package.json" "$dsh_version"
test ! -e "$payload/resources/AgentRuntime" && test ! -e "$speech/$whisper_model"

if "$stage_only"; then
    preserve_stage=true
    printf 'Windows x64 app staged at %s\n' "$payload"
    exit
fi

candidate="$(mktemp "$(dirname "$output")/.aiyoumovie-setup.XXXXXX")"
"$nsis" -V2 "-DVERSION=$version" "-DOUTFILE=$candidate" "-DPAYLOAD=$payload" "-DBRAND_ICON=$icon" \
    "$repo/scripts/package-aiyoumovie-windows.nsi"

verify="$work/verify"
mkdir -p "$verify"
"$seven" x -bd -bso0 "-o$verify" "$candidate"
verify_app="$(python3 - "$payload" "$verify" <<'PY'
import hashlib
from pathlib import Path
import struct
import sys

payload, extracted = map(Path, sys.argv[1:])
apps = list(extracted.rglob('AIYOUMOVIE.exe'))
if len(apps) != 1:
    raise SystemExit(f'No unique AIYOUMOVIE executable in the installer: {apps}')
installed = apps[0].parent

for file in payload.rglob('*'):
    if not file.is_file():
        continue
    copy = installed / file.relative_to(payload)
    if not copy.is_file() or file.stat().st_size != copy.stat().st_size:
        raise SystemExit(f'Missing or short installer file: {file.relative_to(payload)}')
    with file.open('rb') as expected, copy.open('rb') as actual:
        if hashlib.file_digest(expected, 'sha256').digest() != hashlib.file_digest(actual, 'sha256').digest():
            raise SystemExit(f'Installer file checksum mismatch: {file.relative_to(payload)}')

for name in ('AIYOUMOVIE.exe', 'resources/ffmpeg/ffmpeg.exe', 'resources/ffmpeg/ffprobe.exe',
             'resources/Speech/whisper-cli.exe'):
    with (installed / name).open('rb') as f:
        if f.read(2) != b'MZ':
            raise SystemExit(f'Not a Windows executable: {name}')
        f.seek(0x3c)
        f.seek(struct.unpack('<I', f.read(4))[0])
        if f.read(6) != b'PE\0\0\x64\x86':
            raise SystemExit(f'Not an AMD64 executable: {name}')
print(installed)
PY
)"
printf '%s\n' 'Verified extracted installer files against the stage, including all Windows x64 binaries.'
test ! -e "$verify_app/resources/AgentRuntime"
test ! -e "$verify_app/resources/Speech/$whisper_model"
python3 "$repo/scripts/audit-aiyoumovie-payload.py" verify "$verify_app"

chmod 644 "$candidate"
mv -f -- "$candidate" "$output"
candidate=""
printf '%s\n' "$output"
shasum -a 256 "$output"
