#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
identity=${SIGN_IDENTITY:-$(git config --local --get panedock.signIdentity 2>/dev/null || true)}
if [[ ${1:-} == --install && ${identity:--} == - ]]; then
    echo "Choose a stable signing identity for installation. See docs/guide.md." >&2
    exit 1
fi
swift build -c release
binary="$(swift build -c release --show-bin-path)/PaneDock"
destination="$PWD/dist/PaneDock.app"
if [[ ${1:-} == --install ]]; then destination="$HOME/Applications/PaneDock.app"; fi
bundle_id=$(plutil -extract CFBundleIdentifier raw Resources/Info.plist)
if [[ -e "$destination" && "$(plutil -extract CFBundleIdentifier raw "$destination/Contents/Info.plist")" != "$bundle_id" ]]; then
    echo "Another app already exists at $destination" >&2
    exit 1
fi
mkdir -p "$(dirname "$destination")"
stage=$(mktemp -d "$(dirname "$destination")/.panedock-build.XXXXXXXX")
cleanup() {
    if [[ -e "$stage/previous.app" && ! -e "$destination" ]]; then
        mv "$stage/previous.app" "$destination" || return 1
    fi
    rm -rf "$stage"
}
trap cleanup EXIT
app="$stage/PaneDock.app"
icons=.build/PaneDock.iconset
mkdir -p "$icons" "$app/Contents/MacOS" "$app/Contents/Resources"
swift Scripts/Icon.swift "$icons"
iconutil -c icns "$icons" -o "$app/Contents/Resources/PaneDock.icns"
cp Resources/Info.plist "$app/Contents/"
install -m 755 "$binary" "$app/Contents/MacOS/PaneDock"
codesign --force --sign "${identity:--}" --timestamp=none "$app"
codesign --verify --strict --verbose "$app"
if [[ -e "$destination" ]]; then
    mv "$destination" "$stage/previous.app"
fi
mv "$app" "$destination"
echo "$destination"
