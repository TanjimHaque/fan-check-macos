#!/bin/bash
set -euo pipefail
export PATH=/usr/bin:/bin:/usr/sbin:/sbin

if [[ "$EUID" != 0 ]]; then
    printf '%s\n' "Run sudo ./Scripts/verify-hardware.sh from a local Terminal." >&2
    exit 2
fi
if [[ "${1:-}" != "--locked" ]]; then
    [[ "$#" == 0 ]] || exit 2
    exec /usr/bin/lockf -k -t 0 /var/run/io.fancheck.macos.maintenance.lock /bin/bash "$0" --locked
fi
[[ "$#" == 1 ]] || exit 2
label="io.fancheck.macos.controller"
journal="/Library/Application Support/Fan Check/Recovery.pending"
helper="/Applications/Fan Check.app/Contents/Helpers/FanCheckHelper"

fan_modes() {
    local snapshot left right
    snapshot="$("$helper" --probe)" || return 1
    left="$(/usr/bin/plutil -extract fans.0.mode raw -o - - <<< "$snapshot")" || return 1
    right="$(/usr/bin/plutil -extract fans.1.mode raw -o - - <<< "$snapshot")" || return 1
    printf '%s%s\n' "$left" "$right"
}

helper_pid() {
    launchctl print "system/$label" 2>/dev/null |
        awk '$1 == "pid" && $2 == "=" { print $3 }'
}

manual() {
    [[ -e "$journal" && "$(fan_modes)" == 11 ]]
}

automatic() {
    [[ ! -e "$journal" && "$(fan_modes)" == [03][03] ]]
}

if [[ "$(sysctl -n hw.model)" != "MacBookPro18,2" || ! -x "$helper" ]]; then
    printf '%s\n' "Install Fan Check on the supported Mac before running the hardware check." >&2
    exit 1
fi
if [[ ! -t 0 ]] || ! manual; then
    printf '%s\n' "Apply a curve in the installed app and wait for both fans to enter manual mode. Run this script from a local Terminal." >&2
    exit 1
fi
printf '%s\n' "This test sleeps the Mac and restarts the Fan Check helper."
printf '%s\n' "Save your work, press Return to sleep, then wake the Mac with a key."
IFS= read -r _
before_sleep="$(date '+%Y-%m-%d %H:%M:%S')"
old_pid="$(helper_pid)"
[[ -n "$old_pid" ]]
/usr/bin/pmset sleepnow

for ((attempt = 0; attempt < 90; attempt++)); do
    events="$(/usr/bin/log show --start "$before_sleep" --style compact --predicate         'subsystem == "io.fancheck.macos" AND category == "Controller" AND
        (eventMessage == "System control confirmed before sleep" OR eventMessage == "Wake notification received")'         2>/dev/null || true)"
    if [[ "$events" == *"System control confirmed before sleep"* && "$events" == *"Wake notification received"* ]] &&
       manual && [[ "$(helper_pid)" == "$old_pid" ]]; then
        break
    fi
    sleep 1
done
if (( attempt == 90 )); then
    printf '%s\n' "Could not confirm sleep release and same-user wake recovery. Choose System in the app before retrying." >&2
    exit 1
fi
printf '%s\n' "PASS the installed helper released both fans before actual sleep and resumed the curve after wake"
launchctl kill SIGKILL "system/$label"
for ((attempt = 0; attempt < 15; attempt++)); do
    new_pid="$(helper_pid || true)"
    if [[ -n "$new_pid" && "$new_pid" != "$old_pid" ]] && automatic; then
        printf '%s\n' "PASS launchd restarted the installed helper and restored both fans after interruption"
        exit 0
    fi
    sleep 1
done
printf '%s\n' "Could not confirm interrupted-helper recovery. Restart the Mac if System mode cannot be confirmed." >&2
exit 1
