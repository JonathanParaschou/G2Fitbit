# Device acceptance test

Record iPhone model/iOS version, Air firmware, G2 firmware and app build before testing. Upstream authors' hardware reports do not validate this app's combined setup.

1. **Demo:** Launch without pairing. Enable demo, start, pause for 20 seconds, resume and finish. Confirm the paused interval is excluded, demo appears on all displays and history persists after relaunch.
2. **Sensor:** Enable Air sharing, find and explicitly select it. Confirm BPM changes and a disconnected/out-of-contact device never leaves a live-looking old number. After five seconds without measurements, BPM must disappear. Invalid packets must not crash the app.
3. **Glasses:** Pair both G2 arms, observe the HUD, check text updates, tap pause/resume and swipe pages. Leave the page and verify it stays closed until deliberately reopened. A connection status alone must not be treated as proof that content rendered; compare the lens to the phone preview.
4. **Outdoor session:** Enable GPS, start outside and walk/run a known route. Verify phone steps, distance and average pace. Pause and move, then resume; paused movement must not add distance. Poor GPS fixes should not create large jumps. Compare against a reference while allowing for different filtering.
5. **Locked phone:** Run for 30 minutes with the phone locked and in a pocket. Observe BPM and G2 updates throughout, including once with GPS off and once with GPS on. Record gaps and battery use. This is the primary unresolved acceptance criterion.
6. **Recovery:** Put G2 in its case, remove it, take Air briefly out of range and reconnect. Toggle Bluetooth. Verify a cancelled connection cannot change back to Ready. Relaunch the app during a session; it should recover paused, with no invented elapsed time, and allow G2 to reconnect.
7. **Coexistence:** Repeat with Google Health and the Even app running, then with the Even app closed. Record any link contention and document the successful routine for your firmware.

Use Apple's device console if pairing fails. Bluetooth packet logging is disabled by default in the vendored G2 adapter. Do not upload personal workout data while reporting a protocol failure.
