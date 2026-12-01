# Fan Check

Fan Check is a free macOS utility for viewing fan speeds, setting fixed RPM, and making temperature-based curves. A local helper keeps the active profile running after the window closes or the app quits. macOS controls the fans after a restart.

| Light | Dark |
| --- | --- |
| ![Fan Check light appearance with demo data](docs/fan-check-light.png) | ![Fan Check dark appearance with demo data](docs/fan-check-dark.png) |

## Compatibility

| Mac | Live readings | Fan control |
| --- | --- | --- |
| 16-inch MacBook Pro with M1 Max, MacBookPro18,2 | CPU, GPU, and both fans verified on macOS 27.2.1 | Experimental. Live custom targets and return to System verified. Sleep and helper-crash recovery still need hardware validation |
| Other Apple silicon Macs on macOS 14 or newer | Fan readings where the expected SMC keys are available | macOS manages the fans |

The temperature cards show the highest reading from the available mapped CPU and GPU sensors. An em dash means a reading is unavailable. Fan Check uses a model-specific sensor map. The 16-inch M1 Max can enter a low-power mode with both fans parked at 0 RPM. If the firmware declines a request while parked, Fan Check waits for macOS to start the fans and retries once. Choosing **System** cancels a pending boost. [Parked fan behavior](https://github.com/crystalidea/macs-fan-control/issues/731)

## Build and open

Use a native Apple silicon Terminal on macOS 14 or newer. Install Apple’s Command Line Tools if needed with `xcode-select --install`. Full Xcode and a paid developer account are optional.

```sh
git clone https://github.com/TanjimHaque/fan-check-macos.git
cd fan-check-macos
./Scripts/build.sh
open "build/Fan Check.app"
```

You can try all of the controls with sample readings and no administrator setup.

```sh
open -n "build/Fan Check.app" --args --demo
```

## Enable manual control

Build the app first. Review the installer and run it on a supported model.

```sh
sudo ./Scripts/install.sh
open -a "Fan Check"
```

The installer places the locally built app and its helper in Applications, registers a launch daemon, and records the exact code signatures used for communication. Open the installed copy to use the helper. The installer uses the macOS administrator prompt in Terminal. Fan Check never collects a password.

Choose **Fixed** or **Curve**, edit a profile, and apply it. Use **Save changes** for edits you want to keep. The menu bar applies a saved profile and offers a **Use macOS control** switch. A curve’s 0% is the firmware-reported minimum. Each fan’s 100% uses its own reported maximum.

Switch **Link fans** off to edit each fan independently. Drag a curve point or open **Edit exact values** for keyboard entry. Use **Advanced** for temperature hysteresis, cooldown delay, and rate limits. **Max test** runs for 10 seconds, reports each fan’s peak RPM, and restores the preceding mode after a successful test or cancellation. If a fan misses its test speed, Fan Check returns control to macOS.

Choose **System** to stop manual control. The helper also returns control to macOS at high temperatures, when telemetry is missing, on logout, or before sleep. It can resume after wake for the same logged-in user once readings are available. A helper restart starts in System and recovers any previous manual state. The daemon does not access the network and only accepts requests from the active console user through the installed app.

### Update or remove

Quit Fan Check, rebuild, and rerun the installer to update. It restores system control before replacing the app and helper.

```sh
sudo ./Scripts/uninstall.sh
```

Saved profiles remain in your user Library. Restart the Mac if the uninstaller reports it cannot confirm automatic control, then rerun the uninstaller.

## Tests and release

```sh
swift run FanCheckChecks
./Scripts/install.sh --check
"build/Fan Check.app/Contents/Helpers/FanCheckHelper" --probe
```

The first command runs the simulated hardware suite using Command Line Tools. The installer check validates the bundle without administrator access. The probe reads real RPM, mode and temperature data without writing to the controller. Maintainers can run `./Scripts/package-release.sh` from a clean Git checkout to create a versioned source archive and SHA-256 checksum. [Hardware and accessibility release checklist](docs/verification.md)

This release is intended for local source builds. [GitHub Releases](https://github.com/TanjimHaque/fan-check-macos/releases) provides versioned source archives. GitHub Actions runs the controller checks and verifies the app bundle. A future public binary can use a Developer ID certificate and Apple notarization. [Apple’s macOS distribution guidance](https://developer.apple.com/macos/distribution/)

The SMC interface is based on the earlier Fan Check utility. The model sensor map was cross-checked against the [Stats sensor catalog](https://github.com/exelban/stats/blob/master/Modules/Sensors/values.swift) and readings from a MacBookPro18,2.

[MIT license](LICENSE)
