#!/bin/bash
set -euo pipefail

project="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
cd "$project"

if [[ "$(uname -m)" != arm64 ]]; then
    printf '%s\n' "Fan Check builds for Apple silicon Macs." >&2
    exit 1
fi
configuration="${1:-release}"
case "$configuration" in
    debug|release) ;;
    *) printf '%s\n' "Usage: $0 [debug|release]" >&2; exit 2 ;;
esac

/usr/bin/swift build -c "$configuration"
binary_dir="$(/usr/bin/swift build -c "$configuration" --show-bin-path)"
/bin/mkdir -p build
staging="$(/usr/bin/mktemp -d "$project/build/.bundle.XXXXXXXX")"
trap '/bin/rm -rf "$staging"' EXIT
bundle="$staging/Fan Check.app"
mkdir -p "$bundle/Contents/"{MacOS,Helpers,Resources}
/usr/bin/install -m 755 "$binary_dir/FanCheck" "$bundle/Contents/MacOS/FanCheck"
/usr/bin/install -m 755 "$binary_dir/FanCheckHelper" "$bundle/Contents/Helpers/FanCheckHelper"
/usr/bin/install -m 644 Resources/Info.plist "$bundle/Contents/Info.plist"
/usr/bin/install -m 644 Resources/io.fancheck.macos.controller.plist "$bundle/Contents/Resources/io.fancheck.macos.controller.plist"
if [[ -f Resources/FanCheck.icns ]]; then
    /usr/bin/install -m 644 Resources/FanCheck.icns "$bundle/Contents/Resources/FanCheck.icns"
    /usr/libexec/PlistBuddy -c 'Add :CFBundleIconFile string FanCheck' "$bundle/Contents/Info.plist"
fi
/usr/bin/codesign --force --options runtime --sign - --identifier io.fancheck.macos.helper "$bundle/Contents/Helpers/FanCheckHelper"
/usr/bin/codesign --force --options runtime --sign - "$bundle"
/usr/bin/codesign --verify --deep --strict "$bundle"
if [[ -e "build/Fan Check.app" ]]; then /bin/mv "build/Fan Check.app" "$staging/previous.app"; fi
if ! /bin/mv "$bundle" "build/Fan Check.app"; then
    if [[ -e "$staging/previous.app" ]]; then /bin/mv "$staging/previous.app" "build/Fan Check.app"; fi
    exit 1
fi
printf 'Built %s\n' "$project/build/Fan Check.app"
