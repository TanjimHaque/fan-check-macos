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
plist="/Library/LaunchDaemons/$label.plist"
support="/Library/Application Support/Fan Check"
helper="/Applications/Fan Check.app/Contents/Helpers/FanCheckHelper"

if [[ "$(sysctl -n hw.model)" != "MacBookPro18,2" || ! -x "$helper" || ! -f "$plist" ]]; then
    printf '%s\n' "Install Fan Check on the supported Mac before running the hardware check." >&2
    exit 1
fi

if launchctl print "system/$label" >/dev/null 2>&1; then
    launchctl bootout "system/$label"
fi
disconnected=1
start_service() {
    if [[ "$disconnected" == 1 ]]; then
        if ! launchctl bootstrap system "$plist"; then
            "$helper" --recover || true
            return 1
        fi
        disconnected=0
    fi
}
trap start_service EXIT
if [[ -e "$support/Recovery.pending" ]]; then "$helper" --recover; fi

result=0
"$helper" --hardware-check || result=$?
start_service
if [[ "$result" != 137 ]]; then
    printf '%s\n' "The hardware exercise did not reach the interrupted-helper check." >&2
    exit 1
fi
automatic() {
    local probe left right
    probe="$("$helper" --probe)" || return 1
    left="$(/usr/bin/plutil -extract fans.0.mode raw -o - - <<< "$probe")" || return 1
    right="$(/usr/bin/plutil -extract fans.1.mode raw -o - - <<< "$probe")" || return 1
    [[ "$left" == [03] && "$right" == [03] && ! -e "$support/Recovery.pending" ]]
}
helper_pid() {
    launchctl print "system/$label" 2>/dev/null |
        awk '$1 == "pid" && $2 == "=" { print $3 }'
}
recovered=0
for ((attempt = 0; attempt < 15; attempt++)); do
    if automatic; then recovered=1; break; fi
    sleep 1
done
if [[ "$recovered" != 1 ]]; then
    printf '%s\n' "The helper did not verify crash recovery before the deadline." >&2
    exit 1
fi
printf '%s\n' "PASS the production helper consumed the crash journal and restored automatic control"

previous_pid="$(helper_pid)"
[[ -n "$previous_pid" ]] || exit 1
launchctl kill SIGKILL "system/$label"
for ((attempt = 0; attempt < 15; attempt++)); do
    current_pid="$(helper_pid || true)"
    if [[ -n "$current_pid" && "$current_pid" != "$previous_pid" ]] && automatic; then
        printf '%s\n' "PASS launchd automatically restarted the installed helper in System mode"
        exit 0
    fi
    sleep 1
done
printf '%s\n' "launchd did not restore the installed helper before the deadline." >&2
exit 1
