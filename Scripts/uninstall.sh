#!/bin/bash
set -euo pipefail
export PATH=/usr/bin:/bin:/usr/sbin:/sbin

if [[ "$EUID" != 0 ]]; then
    printf '%s\n' "Run sudo ./Scripts/uninstall.sh." >&2
    exit 2
fi
if [[ "${1:-}" != "--locked" ]]; then
    [[ "$#" == 0 ]] || exit 2
    exec /usr/bin/lockf -k -t 0 /var/run/io.fancheck.macos.maintenance.lock /bin/bash "$0" --locked
fi
[[ "$#" == 1 ]] || exit 2
app="/Applications/Fan Check.app"
support="/Library/Application Support/Fan Check"
label="io.fancheck.macos.controller"
plist="/Library/LaunchDaemons/$label.plist"
helper="$app/Contents/Helpers/FanCheckHelper"

if [[ ! -f "$support/Identity.plist" ]]; then
    printf '%s\n' "The Fan Check helper has no installed identity."
    exit 0
fi
if [[ -L "$support" || -L "$support/Identity.plist" || -L "$app" || -L "$plist" ||
      "$(stat -f '%u:%p' "$support")" != "0:40755" ||
      "$(stat -f '%u' "$support/Identity.plist")" != 0 ||
      "$(stat -f '%u' "$app")" != 0 ]] ||
    ! /usr/bin/codesign --verify -R='identifier "io.fancheck.macos.helper"' "$helper" ||
    ! /usr/bin/codesign --verify --deep --strict -R='identifier "io.fancheck.macos"' "$app"; then
    printf '%s\n' "A Fan Check installation path or signature failed verification." >&2
    exit 1
fi
if launchctl print "system/$label" >/dev/null 2>&1; then
    launchctl bootout "system/$label"
fi
if ! "$helper" --recover; then
    if [[ -f "$plist" ]]; then launchctl bootstrap system "$plist" || true; fi
    exit 1
fi
rm -f "$plist" "$support/Identity.plist" "$support/Controller.lock"
rm -rf "$app"
rmdir "$support" 2>/dev/null || true
printf '%s\n' "Fan Check was removed. Saved profiles remain in your user Library."
