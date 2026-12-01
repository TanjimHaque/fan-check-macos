# Release verification

Use a clean source checkout and run the build, smoke checks and read-only probe in the README. Test the hardware claims on a 16-inch M1 Max MacBookPro18,2 with administrator authorization before listing manual writes as verified.

## 1.0.0 verification

- On MacBookPro18,2 with macOS 27.2.1, both fans tracked fixed targets of 2,200 and 2,600 RPM. The installed app switched between fixed control and a curve with distinct fan targets. Its timed max test reported peaks of approximately 5,400 and 5,820 RPM and returned to the preceding curve.
- On that Mac, the installed helper verified both fans were automatic before actual sleep, resumed the same user's curve after wake, and returned both fans to automatic after launchd restarted the interrupted helper. The uninstaller removed the app and service, and a clean reinstall opened in System mode.
- macOS accessibility inspection confirmed that live fan readings expose actual and target RPM and that the curve's numeric fields expose individual labels and units. The exact-value editor accepted focus and an edit. Adding and removing a point updated the editable list. Both light and dark appearances were rendered and inspected.
- A separately built client was rejected by the installed helper. The release archive built from a clean extraction. The 20 simulated controller cases include session changes and restart recovery. The app-level profile check covers saving and reopening data, export and import, duplication, naming, and deletion.

## UI

- Open Demo mode in macOS Light and Dark appearance. Check that the chart, fan status, and profile controls remain readable at the minimum window size.
- Select a point on the chart and drag it, add a point, remove it, and verify the result in **Edit exact values**.
- Enable keyboard navigation in macOS. Tab to the control mode, profile picker, exact-value fields, advanced controls, and Apply. Use VoiceOver to confirm that fan cards announce actual and target RPM and that each exact-value field announces its point and unit.
- Save, duplicate, export, import, rename and delete profiles. Confirm that closing the window and quitting the app preserve saved profiles.
- Exercise **Max test** through completion and cancellation, and confirm it restores the prior mode.

## Live controller

On the supported Mac, close other fan utilities, apply a curve in the installed app, and run `sudo ./Scripts/verify-hardware.sh` from a local Terminal. The script verifies actual sleep and same-user resume. It then interrupts the installed helper and checks that launchd restarts it in System mode. Save your work first and wake the Mac with a key after the display turns off.

- Close other fan utilities, install the helper, and open the installed app. Verify the probe agrees with the live cards. Confirm that authentication prevents a modified or differently signed app from reaching the helper.
- With both fans running under macOS, choose **Fixed**. Set Fan 1 to 2,200 RPM and Fan 2 to 2,600 RPM. Confirm the target moves immediately and measured speed approaches each setting. Choose **System** and verify both SMC modes are automatic.
- Apply a curve with different fan settings. Run an ordinary CPU-intensive workload, observe the temperature marker crossing a point, and confirm actual and target RPM follow their separate curves. End the workload and verify the cooldown and ramp-down.
- Quit the app with a curve active, then check that the probe still shows manual mode. Reopen and choose **System**.
- While a custom profile is active, sleep and wake the Mac. Confirm macOS regains control during sleep and that the same user’s profile can resume with fresh readings. Confirm that a logout and a restart both clear active control.
- While a custom profile is active, use administrator approval to stop the helper with `sudo launchctl kill SIGKILL system/io.fancheck.macos.controller`. Confirm the restarted service recovers both fans, starts in System, and clears its recovery record. Uninstall and verify that the app and launch service are removed.
- Record the Mac model, macOS version, and measured speeds when validating a new hardware or OS configuration.
