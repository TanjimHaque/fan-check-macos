# Changelog

## 1.0.0

- Added measured peak RPM and a pass or fail result to the 10-second max test. A failed test returns fan control to macOS.
- Improved firmware target confirmation and made the System action take priority over an outstanding control request.
- Added recovery across sleep, user changes, and helper replacement. Fan Check keeps the recovery record until a new process can verify that both fans are under macOS control.
- Serialized installation, updates, and removal to prevent competing helpers from writing at the same time.
- Added saved-profile workflow checks and versioned source archives with SHA-256 checksums.

## 0.1.1

- First public preview with live readings, fixed speeds, editable curves, saved profiles, and menu bar controls.
