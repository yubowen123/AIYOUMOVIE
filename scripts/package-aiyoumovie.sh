#!/bin/bash
set -euo pipefail

repo_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
app_name="AIYOUMOVIE"
bundle_id="com.aiyou.movie"
app="$repo_dir/dist/$app_name.app"
output=""

usage() {
    echo "Usage: scripts/package-aiyoumovie.sh [--app /path/AIYOUMOVIE.app] [--output /path/AIYOUMOVIE.dmg|AIYOUMOVIE.pkg]"
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --app|--output)
            if [[ $# -lt 2 || "$2" == --* ]]; then usage >&2; exit 2; fi
            if [[ "$1" == --app ]]; then app="$2"; else output="$2"; fi
            shift 2
            ;;
        -h|--help) usage; exit ;;
        *) usage >&2; exit 2 ;;
    esac
done

verify_app() {
    local bundle="$1" contents setup file
    contents="$bundle/Contents"
    setup="$contents/Resources/AgentSetup"
    if [[ "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$contents/Info.plist" 2>/dev/null || true)" != "$bundle_id" ]]; then
        echo "No $app_name app bundle at $bundle." >&2
        return 1
    fi
    if [[ ! -x "$contents/MacOS/$app_name" || ! -x "$contents/MacOS/ffmpeg" ||
          ! -f "$contents/Resources/Base.mp4" || ! -s "$contents/Resources/AudioCatalog.json" ||
          ! -s "$contents/Resources/ActivationSigningPublicKey.txt" ||
          ! -s "$contents/Resources/GlimmerWeChatQRCode.png" ||
          ! -s "$contents/Resources/DefaultEditingSkills.json" || ! -s "$contents/Resources/InstallDefaultEditingSkills.cjs" ||
          -e "$contents/Resources/MovieOpenCode.cjs" ||
          -e "$contents/Resources/AgentRuntime" ]]; then
        echo "Expected an editor app with an audio catalog and on-demand DSH." >&2
        return 1
    fi
    for file in install-dsh.cjs package.json package-lock.json movie.patch.yml movie-web.patch.yml movie-web.mjs \
        movie-skills/package.json movie-skills/host.mjs movie-skills/client.js; do
        [[ -s "$setup/$file" ]] || { echo "Missing DSH setup file: $file" >&2; return 1; }
    done
    codesign --verify --deep --strict "$bundle"
    python3 "$repo_dir/scripts/audit-aiyoumovie-payload.py" verify "$bundle"
}

verify_app "$app"
version="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$app/Contents/Info.plist")"
if [[ ! "$version" =~ ^[0-9]+(\.[0-9]+)+$ ]]; then
    echo "Invalid app version: $version" >&2
    exit 1
fi
output="${output:-$repo_dir/dist/$app_name-$version-macos-arm64.dmg}"
if [[ "$output" != *.dmg && "$output" != *.pkg ]]; then usage >&2; exit 2; fi

mkdir -p "$(dirname "$output")"
output_parent="$(cd "$(dirname "$output")" && pwd -P)"
output="$output_parent/$(basename "$output")"
if [[ -L "$output" || -d "$output" ]]; then
    echo "The output path is a symlink or directory." >&2
    exit 1
fi

work="$(mktemp -d "$output_parent/.aiyoumovie-package.XXXXXX")"
mount_dir="$work/mount"
mounted=false
cleanup() {
    if "$mounted"; then
        hdiutil detach "$mount_dir" -quiet || hdiutil detach "$mount_dir" -force -quiet || return
    fi
    rm -rf "$work"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

payload="$work/payload"
mkdir "$payload"
ditto --norsrc --noextattr "$app" "$payload/$app_name.app"

# Only the canonical app bundle belongs to the installer. Projects, preferences and
# workbenches already live in the user's Application Support directory.
cat > "$work/components.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><array><dict>
    <key>RootRelativeBundlePath</key><string>$app_name.app</string>
    <key>BundleIsRelocatable</key><false/>
    <key>BundleIsVersionChecked</key><true/>
    <key>BundleHasStrictIdentifier</key><true/>
    <key>BundleOverwriteAction</key><string>upgrade</string>
</dict></array></plist>
PLIST

install_id="$bundle_id.install"
pkgbuild --quiet --root "$payload" --component-plist "$work/components.plist" \
    --install-location /Applications --identifier "$install_id" --version "$version" "$work/app.pkg"

cat > "$work/Distribution" <<XML
<?xml version="1.0" encoding="UTF-8"?>
<installer-gui-script minSpecVersion="2">
    <title>AIYOUMOVIE</title>
    <options customize="never" hostArchitectures="arm64"/>
    <domains enable_anywhere="false" enable_currentUserHome="false" enable_localSystem="true"/>
    <allowed-os-versions><os-version min="14.0"/></allowed-os-versions>
    <choices-outline><line choice="application"/></choices-outline>
    <choice id="application" visible="false"><pkg-ref id="$install_id"/></choice>
    <pkg-ref id="$install_id" version="$version">app.pkg</pkg-ref>
    <pkg-ref id="$install_id"><must-close><app id="$bundle_id"/></must-close></pkg-ref>
</installer-gui-script>
XML

signing=()
if [[ -n "${AIYOUMOVIE_INSTALLER_SIGN_IDENTITY:-}" ]]; then
    signing=(--sign "$AIYOUMOVIE_INSTALLER_SIGN_IDENTITY")
fi
installer="$work/$app_name.pkg"
# Bash 3.2 with nounset needs the guarded expansion for an empty array.
productbuild --quiet --distribution "$work/Distribution" --package-path "$work" \
    ${signing[@]+"${signing[@]}"} "$installer"

if [[ "$output" == *.pkg ]]; then
    mv -f "$installer" "$output"
    printf '%s\n' "$output"
    exit
fi

# Older clients already verify the .dmg artifact and open it with Finder.
# The image points those clients to the same installer as the standalone .pkg.
stage="$work/stage"
candidate="$work/installer.dmg"
mkdir "$stage" "$mount_dir"
cp "$installer" "$stage/$app_name.pkg"

hdiutil create -volname "$app_name" -srcfolder "$stage" -fs APFS -format UDZO -quiet "$candidate"
hdiutil verify "$candidate" -quiet
hdiutil attach "$candidate" -readonly -nobrowse -mountpoint "$mount_dir" -quiet
mounted=true

cmp -s "$installer" "$mount_dir/$app_name.pkg"
hdiutil detach "$mount_dir" -quiet
mounted=false

mv -f "$candidate" "$output"
printf '%s\n' "$output"
