#!/bin/bash
set -euo pipefail

repo_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
app_name="AIYOUMOVIE"
bundle_id="com.aiyou.movie"
output="$repo_dir/dist/$app_name.app"
runtime=""
typecheck=false

usage() {
    echo "Usage: scripts/build-aiyoumovie.sh [--output /path/AIYOUMOVIE.app] [--runtime /path/staged] [--typecheck]"
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --output|--runtime)
            if [[ $# -lt 2 || "$2" == --* ]]; then usage >&2; exit 2; fi
            if [[ "$1" == --output ]]; then
                output="$2"
            else
                runtime="$2"
            fi
            shift 2
            ;;
        --typecheck) typecheck=true; shift ;;
        -h|--help) usage; exit ;;
        *) usage >&2; exit 2 ;;
    esac
done

if [[ "$(uname -s)-$(uname -m)" != Darwin-arm64 ]]; then
    echo "AIYOUMOVIE requires an Apple silicon Mac." >&2
    exit 1
fi

sdk="$(xcrun --sdk macosx --show-sdk-path)"
sdk_version="$(xcrun --sdk macosx --show-sdk-version)"
if (( ${sdk_version%%.*} < 26 )); then
    echo "AIYOUMOVIE needs the macOS 26 SDK or newer. Selected SDK is $sdk_version." >&2
    exit 1
fi

swift_flags=(-swift-version 5 -target arm64-apple-macosx14.0 -sdk "$sdk"
    -module-name AIYOUMOVIE -whole-module-optimization)
if [[ "$(xcrun --find swiftc)" == */CommandLineTools/* ]]; then
    swift_flags+=(-D AIYOU_CLT_BUILD)
fi
if (( ${sdk_version%%.*} >= 27 )); then
    swift_flags+=(-D AIYOU_FOUNDATION_MODELS_VISION)
fi

sources=()
while IFS= read -r -d '' file; do
    sources+=("$file")
done < <(find "$repo_dir/Editroom" -name '*.swift' -type f -print0)

if "$typecheck"; then
    xcrun swiftc -typecheck "${swift_flags[@]}" "${sources[@]}"
    exit
fi

if [[ "$(basename "$output")" != "$app_name.app" ]]; then
    echo "The output must be named $app_name.app." >&2
    exit 2
fi
if [[ -n "$runtime" ]]; then
    if [[ ! -x "$runtime/bin/node" || ! -f "$runtime/node_modules/@deepseek-ai/dsh/lib/bin.js" || ! -f "$runtime/movie.patch.yml" ||
        ! -f "$runtime/movie-web.patch.yml" || ! -f "$runtime/movie-web.mjs" ]]; then
        echo "The DSH runtime is incomplete. Prepare it with AgentRuntime/prepare.sh." >&2
        exit 1
    fi
fi

setup_files=(install-dsh.cjs package.json package-lock.json movie.patch.yml movie-web.patch.yml movie-web.mjs)
for file in "${setup_files[@]}"; do
    [[ -s "$repo_dir/AgentRuntime/$file" ]] || { echo "Missing DSH setup file: $file" >&2; exit 1; }
done
source_revision="$(bash "$repo_dir/scripts/aiyoumovie-source-revision.sh" "$repo_dir")"

mkdir -p "$(dirname "$output")"
output_parent="$(cd "$(dirname "$output")" && pwd -P)"
output="$output_parent/$app_name.app"
if [[ -L "$output" || ( -e "$output" && "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$output/Contents/Info.plist" 2>/dev/null || true)" != "$bundle_id" ) ]]; then
    echo "The output already exists and is not an AIYOUMOVIE bundle." >&2
    exit 1
fi

work="$(mktemp -d "$output_parent/.aiyoumovie-build.XXXXXX")"
cleanup() {
    if [[ -e "$work/previous.app" && ! -e "$output" ]]; then
        mv "$work/previous.app" "$output" || return
    fi
    rm -rf "$work"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

app="$work/$app_name.app"
contents="$app/Contents"
resources="$contents/Resources"
mkdir -p "$contents/MacOS" "$resources"

echo "Compiling $app_name with macOS SDK $sdk_version"
xcrun swiftc "${swift_flags[@]}" -O -num-threads 8 "${sources[@]}" -o "$contents/MacOS/$app_name"

plist="$contents/Info.plist"
cp "$repo_dir/Info.plist" "$plist"
/usr/libexec/PlistBuddy \
    -c "Add :CFBundleName string $app_name" \
    -c "Add :CFBundleDisplayName string $app_name" \
    -c "Add :CFBundleIdentifier string $bundle_id" \
    -c "Add :CFBundleExecutable string $app_name" \
    -c "Add :CFBundlePackageType string APPL" \
    -c "Add :CFBundleInfoDictionaryVersion string 6.0" \
    -c "Add :CFBundleShortVersionString string 0.1.27" \
    -c "Add :CFBundleVersion string 28" \
    -c "Add :AIYOUMOVIEActivationOrigin string https://movie-activate.glimmervibe.cn" \
    -c "Add :AIYOUMOVIESourceRevision string $source_revision" \
    -c "Add :CFBundleIconFile string AppIcon" \
    -c "Add :LSMinimumSystemVersion string 14.0" \
    -c "Add :LSApplicationCategoryType string public.app-category.video" \
    "$plist" >/dev/null

ditto "$repo_dir/Editroom/Resources" "$resources"
rm -f "$resources/MovieOpenCode.cjs"
cp "$repo_dir/LICENSE" "$resources/Editroom-LICENSE.txt"
cp "$repo_dir/Vendor/ffmpeg/README.md" "$resources/FFmpeg-NOTICE.txt"
install -m 755 "$repo_dir/Vendor/ffmpeg/ffmpeg" "$contents/MacOS/ffmpeg"
mkdir "$resources/AgentSetup"
ditto "$repo_dir/AgentRuntime/movie-skills" "$resources/AgentSetup/movie-skills"
for file in "${setup_files[@]}"; do
    cp "$repo_dir/AgentRuntime/$file" "$resources/AgentSetup/"
done

iconset="$work/AppIcon.iconset"
mkdir "$iconset"
for size in 16 32 128 256 512; do
    source_base="$repo_dir/Editroom/Assets.xcassets/AppIcon.appiconset/icon_${size}x${size}"
    cp "${source_base}@1x.png" "$iconset/icon_${size}x${size}.png"
    cp "${source_base}@2x.png" "$iconset/icon_${size}x${size}@2x.png"
done
iconutil -c icns -o "$resources/AppIcon.icns" "$iconset"

if [[ -n "$runtime" ]]; then
    ditto --norsrc --noextattr "$runtime" "$resources/AgentRuntime"
    cp "$repo_dir/AgentRuntime/"{movie.patch.yml,movie-web.patch.yml,movie-web.mjs} "$resources/AgentRuntime/"
    ditto "$repo_dir/AgentRuntime/movie-skills" "$resources/AgentRuntime/movie-skills"
    python3 "$repo_dir/scripts/prepare-aiyoumovie-release-runtime.py" "$resources/AgentRuntime"
fi
python3 "$repo_dir/scripts/audit-aiyoumovie-payload.py" strip "$app"
if [[ -n "$runtime" ]]; then
    "$resources/AgentRuntime/bin/node" -e 'const load = require("node:module").createRequire(process.argv[1]); load("openai"); load("@anthropic-ai/sdk");' \
        "$resources/AgentRuntime/package.json"
    codesign --force --sign - "$resources/AgentRuntime/bin/node"
fi
codesign --force --sign - "$contents/MacOS/ffmpeg"
codesign --force --sign - "$app"
codesign --verify --deep --strict "$app"

if [[ -e "$output" ]]; then mv "$output" "$work/previous.app"; fi
mv "$app" "$output"
printf '%s\n' "$output"
