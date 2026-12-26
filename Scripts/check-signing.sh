#!/bin/bash
# Verify a changed build against the same requirement macOS would remember.
set -euo pipefail
cd "$(dirname "$0")/.."
app=${1:-dist/PaneDock.app}
identity=${SIGN_IDENTITY:-$(git config --local --get panedock.signIdentity 2>/dev/null || true)}
if [[ ${identity:--} == - ]]; then
    echo "This check needs a stable signing identity. See docs/guide.md." >&2
    exit 1
fi
codesign --verify --strict "$app"
requirement=$(codesign -dr - "$app" 2>&1 | sed -n 's/.*designated => //p')
[[ -n "$requirement" ]] || exit 1
temp=$(mktemp -d)
trap 'rm -rf "$temp"' EXIT
next="$temp/PaneDock.app"
ditto "$app" "$next"
plutil -replace CFBundleVersion -string "99999" "$next/Contents/Info.plist"
codesign --force --sign "$identity" --timestamp=none "$next"
codesign --verify --strict -R "=$requirement" "$next"
echo "The updated build satisfies the original signing requirement."
