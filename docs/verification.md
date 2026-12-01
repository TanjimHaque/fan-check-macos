# Release verification

Use a clean source checkout and run the build, smoke checks and read-only probe in the README. Test the hardware claims on a 16-inch M1 Max MacBookPro18,2 with administrator authorization before listing manual writes as verified.

During local testing on macOS 27.2.1, both fans accepted custom targets. One sample showed about 4,947 and 5,370 RPM against targets of 4,963 and 5,348 RPM. The helper also logged a return to System. The simulated controller covers sleep and helper restart. Repeat those recovery checks on hardware before ending the preview phase.

## UI

- Open Demo mode in macOS Light and Dark appearance. Check that the chart, fan status, and profile controls remain readable at the minimum window size.
- Select a point on the chart and drag it, add a point, remove it, and verify the result in **Edit exact values**.
- Enable keyboard navigation in macOS. Tab to the control mode, profile picker, exact-value fields, advanced controls, and Apply. Use VoiceOver to confirm that fan cards announce actual and target RPM and that each exact-value field announces its point and unit.
- Save, duplicate, export, import, rename and delete profiles. Confirm that closing the window and quitting the app preserve saved profiles.
- Exercise **Max test** through completion and cancellation, and confirm it restores the prior mode.

## Live controller

On the supported Mac, `sudo ./Scripts/verify-hardware.sh` exercises fixed targets, independent curves, the timed max test, a real sleep and wake, interrupted-control recovery, and automatic launchd restart. Close the app and other fan utilities first. The test sleeps the Mac once and waits for you to wake it. It starts the installed helper again in System mode when finished.

- Close other fan utilities, install the helper, and open the installed app. Verify the probe agrees with the live cards. Confirm that authentication prevents a modified or differently signed app from reaching the helper.
- With both fans running under macOS, choose **Fixed**. Set Fan 1 to 2,200 RPM and Fan 2 to 2,600 RPM. Confirm the target moves immediately and measured speed approaches each setting. Choose **System** and verify both SMC modes are automatic.
- Apply a curve with different fan settings. Run an ordinary CPU-intensive workload, observe the temperature marker crossing a point, and confirm actual and target RPM follow their separate curves. End the workload and verify the cooldown and ramp-down.
- Quit the app with a curve active, then check that the probe still shows manual mode. Reopen and choose **System**.
- While a custom profile is active, sleep and wake the Mac. Confirm macOS regains control during sleep and that the same user’s profile can resume with fresh readings. Confirm that a logout and a restart both clear active control.
- While a custom profile is active, use administrator approval to stop the helper with `sudo launchctl kill SIGKILL system/io.fancheck.macos.controller`. Confirm the restarted service recovers both fans, starts in System, and clears its recovery record. Uninstall and verify that the app and launch service are removed.
- Record model, macOS version, and observed speeds. Keep hardware support marked experimental until these checks pass.
