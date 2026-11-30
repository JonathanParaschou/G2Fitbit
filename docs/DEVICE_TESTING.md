# Device acceptance test

Record iPhone model/iOS version, Air firmware, G2 firmware and app build before testing. Upstream authors' hardware reports do not validate this app's combined setup.

1. **History:** Add a manual workout, relaunch to confirm it was saved, then delete it. Allow Google Health to write Exercise to Apple Health. Confirm a Google Health workout appears after sync. Delete it from Air HUD and confirm a refresh keeps it hidden while Google Health still shows the original.
2. **Sensor:** Enable Air sharing, find and explicitly select it. Confirm BPM changes and a disconnected/out-of-contact device never leaves a live-looking old number. After five seconds without measurements, BPM must disappear. Invalid packets must not crash the app.
3. **Glasses:** Pair both G2 arms, observe the HUD, check text updates, tap pause/resume and swipe pages. Check both Treadmill pages for time, heart rate, and synced steps. Leave the page and verify it stays closed until reopened with **Show HUD** in Devices.
4. **Outdoor session:** Enable GPS, start outside and walk/run a known route. Verify phone steps, distance and average pace. Pause and move, then resume; paused movement must not add distance. Poor GPS fixes should not create large jumps. Compare against a reference while allowing for different filtering.
5. **Locked phone:** Run for 30 minutes with the phone locked and in a pocket. Observe BPM and G2 updates throughout, including once with GPS off and once with GPS on. Record gaps and battery use. This is the primary unresolved acceptance criterion.
6. **Recovery:** Put G2 in its case, remove it, take Air briefly out of range and reconnect. Toggle Bluetooth. Verify a cancelled connection cannot change back to Ready. Relaunch the app during a session; it should recover paused, with no invented elapsed time, and allow G2 to reconnect.
7. **Coexistence:** Repeat with Google Health and the Even app running, then with the Even app closed. Record any link contention and document the successful routine for your firmware.

Use Apple's device console if pairing fails. Bluetooth packet logging is disabled by default in the vendored G2 adapter. Do not upload personal workout data while reporting a protocol failure.
