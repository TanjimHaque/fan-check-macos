#!/bin/bash
set -euo pipefail
export LC_ALL=C

source_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
output_dir="${1:-$source_dir/build/release}"
mkdir -p "$output_dir"
output_dir="$(cd "$output_dir" && pwd -P)"
cd "$source_dir"

if ! git diff --quiet HEAD --; then
    printf '%s\n' "Commit tracked changes before packaging a release." >&2
    exit 1
fi
version="$(/usr/bin/plutil -extract CFBundleShortVersionString raw -o - Resources/Info.plist)"
if [[ ! "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    printf '%s\n' "Use a numeric release version in Resources/Info.plist." >&2
    exit 1
fi

staging="$(mktemp -d "$output_dir/.fan-check-release.XXXXXXXX")"
trap 'rm -rf "$staging"' EXIT
archive="Fan-Check-$version-source.tar.gz"
git archive --format=tar --prefix="fan-check-macos-$version/" HEAD |
    /usr/bin/gzip -n -9 > "$staging/$archive"

(
    cd "$staging"
    /usr/bin/tar -tzf "$archive" > inventory
    /usr/bin/grep -Fxq "fan-check-macos-$version/README.md" inventory
    /usr/bin/grep -Fxq "fan-check-macos-$version/LICENSE" inventory
    /usr/bin/grep -Fxq "fan-check-macos-$version/Scripts/build.sh" inventory
    /usr/bin/shasum -a 256 "$archive" > "$archive.sha256"
    /usr/bin/shasum -a 256 -c "$archive.sha256"
)
mv "$staging/$archive" "$staging/$archive.sha256" "$output_dir/"
