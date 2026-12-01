#!/bin/bash
set -euo pipefail
umask 022
export PATH=/usr/bin:/bin:/usr/sbin:/sbin

project="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
source_app="$project/build/Fan Check.app"
destination="/Applications/Fan Check.app"
support="/Library/Application Support/Fan Check"
identity="$support/Identity.plist"
label="io.fancheck.macos.controller"
plist="/Library/LaunchDaemons/$label.plist"
helper_relative="Contents/Helpers/FanCheckHelper"
plist_relative="Contents/Resources/$label.plist"

hash_of() {
    /usr/bin/codesign --display --verbose=4 "$1" 2>&1 | /usr/bin/awk -F= '$1 == "CDHash" { print $2 }'
}

validate() {
    local app="$1"
    [[ -d "$app" && ! -L "$app" && -x "$app/$helper_relative" ]] || return 1
    [[ -z "$(find "$app" -type l -print -quit)" ]] || return 1
    [[ "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$app/Contents/Info.plist")" == "io.fancheck.macos" ]] || return 1
    /usr/bin/codesign --verify --deep --strict "$app" || return 1
    /usr/bin/codesign --verify -R='identifier "io.fancheck.macos.helper"' "$app/$helper_relative" || return 1
    /usr/bin/plutil -lint "$app/$plist_relative" >/dev/null || return 1
    local app_hash helper_hash
    app_hash="$(hash_of "$app")" || return 1
    helper_hash="$(hash_of "$app/$helper_relative")" || return 1
    [[ "$app_hash" =~ ^[a-f0-9]{40}$ && "$helper_hash" =~ ^[a-f0-9]{40}$ ]] || return 1
    /usr/bin/codesign --verify -R="identifier \"io.fancheck.macos\" and cdhash H\"$app_hash\"" "$app" || return 1
    /usr/bin/codesign --verify -R="identifier \"io.fancheck.macos.helper\" and cdhash H\"$helper_hash\"" "$app/$helper_relative"
}

if [[ "${1:-}" == "--check" && "$#" == 1 ]]; then
    validate "$source_app"
    printf '%s\n' "Application, helper, code signatures, and launch manifest validated."
    exit 0
fi
if [[ "$EUID" != 0 ]]; then
    printf '%s\n' "Run ./Scripts/build.sh and then sudo ./Scripts/install.sh." >&2
    exit 2
fi
if [[ "${1:-}" != "--locked" ]]; then
    [[ "$#" == 0 ]] || exit 2
    exec /usr/bin/lockf -k -t 0 /var/run/io.fancheck.macos.maintenance.lock /bin/bash "$0" --locked
fi
[[ "$#" == 1 ]] || exit 2
if [[ "$(sysctl -n hw.model)" != "MacBookPro18,2" ]]; then
    printf '%s\n' "This Mac can run the monitor. The control helper is available on MacBookPro18,2." >&2
    exit 1
fi
if ! validate "$source_app"; then
    printf '%s\n' "The built app is missing or failed verification. Run ./Scripts/build.sh first." >&2
    exit 1
fi
if [[ -L "$destination" || -L "$support" || -L "$plist" || -L "$identity" ]]; then
    printf '%s\n' "A Fan Check installation path points somewhere else." >&2
    exit 1
fi
if [[ -e "$destination" || -e "$plist" ]]; then
    if [[ ! -f "$identity" || "$(stat -f '%u' "$identity")" != 0 ]] || ! validate "$destination"; then
        printf '%s\n' "Move the existing Fan Check.app out of Applications before installing." >&2
        exit 1
    fi
fi
if [[ -e "$support" && "$(stat -f '%u:%p' "$support")" != "0:40755" ]]; then
    printf '%s\n' "The Fan Check system directory has unexpected permissions." >&2
    exit 1
fi
install -d -o root -g wheel -m 755 "$support"
staging="$(mktemp -d /Applications/.fan-check-install.XXXXXXXX)"
backup="$(mktemp -d "$support/.backup.XXXXXXXX")"
changed=0
finished=0
old_stopped=0
cleanup() {
    if [[ "$finished" == 0 && "$changed" == 1 ]]; then
        launchctl bootout "system/$label" 2>/dev/null || true
        rm -rf "$destination"
        rm -f "$identity" "$plist"
        if [[ -e "$staging/previous.app" ]]; then mv "$staging/previous.app" "$destination"; fi
        if [[ -e "$backup/Identity.plist" ]]; then mv "$backup/Identity.plist" "$identity"; fi
        if [[ -e "$backup/daemon.plist" ]]; then mv "$backup/daemon.plist" "$plist"; fi
    fi
    if [[ "$finished" == 0 && "$old_stopped" == 1 && -f "$plist" ]]; then
        launchctl bootstrap system "$plist" || true
    fi
    rm -rf "$staging" "$backup"
}
trap cleanup EXIT

stage_app="$staging/new.app"
ditto --noextattr --noqtn "$source_app" "$stage_app"
chown -R root:wheel "$stage_app"
chmod -R go-w "$stage_app"
validate "$stage_app"
app_hash="$(hash_of "$stage_app")"
helper_hash="$(hash_of "$stage_app/$helper_relative")"
cat > "$backup/new-identity.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "https://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>appHash</key><string>$app_hash</string>
<key>helperHash</key><string>$helper_hash</string>
</dict></plist>
PLIST
plutil -lint "$backup/new-identity.plist" >/dev/null
if [[ -e "$identity" ]]; then cp -p "$identity" "$backup/Identity.plist"; fi
if [[ -e "$plist" ]]; then cp -p "$plist" "$backup/daemon.plist"; fi

if launchctl print "system/$label" >/dev/null 2>&1; then
    launchctl bootout "system/$label"
    old_stopped=1
fi
if [[ -e "$support/Recovery.pending" ]]; then
    "$stage_app/$helper_relative" --recover
fi

if [[ -e "$destination" ]]; then mv "$destination" "$staging/previous.app"; fi
changed=1
mv "$stage_app" "$destination"
install -o root -g wheel -m 644 "$backup/new-identity.plist" "$identity"
install -o root -g wheel -m 644 "$destination/$plist_relative" "$plist"
launchctl enable "system/$label"
launchctl bootstrap system "$plist"
finished=1
printf '%s\n' "Open Fan Check from Applications. Fan control starts in System mode."
