# Air HUD

A native iPhone prototype that reads live heart rate from Fitbit Air over Bluetooth and sends a compact workout display to Even Realities G2 glasses. The live path runs locally; it requires no cloud account or server.

## Included

- User-selected Bluetooth heart-rate sensor, 8/16-bit measurement parsing, sensor-contact handling, reconnect and stale-reading detection.
- Start, pause, resume and finish a workout. Active duration, average/minimum/maximum heart rate and measured time in zone.
- Optional iPhone GPS for outdoor running/walking distance and average active pace. Phone-derived steps are labeled separately from Fitbit data.
- G2 native text containers, acknowledgement tracking, coalesced updates and glasses tap/swipe controls.
- Demo sensor, distance and steps, labeled on the phone, glasses and saved workouts.
- Local workout history, periodic atomic saves and paused recovery after an app relaunch.
- Swift package unit tests and a macOS CI workflow that builds the iOS app.

Fitbit cloud steps, calories, automatic workout detection/history, Apple Health export and live instantaneous pace are not implemented. This app records its own workout session; starting it does not start a workout in Google Health. GPS filtering is tuned for running/walking, not cycling.

## Run on an iPhone

You need a Mac with Xcode 15 or later, an Apple signing account, and an iPhone on iOS 17 or later. A simulator can run demo mode, but Bluetooth requires a physical iPhone.

Open `ios/AirHUD.xcodeproj` in Xcode. Keep the whole project folder together: the app links the local Swift package in its parent directory.

To regenerate the project after changing `ios/project.yml`:

```sh
brew install xcodegen
cd ios
xcodegen generate
open AirHUD.xcodeproj
```

In Xcode, choose the **AirHUD** target → **Signing & Capabilities**, select your Team and use a unique bundle identifier. Select your iPhone and run. If prompted on the phone, trust the developer and enable Developer Mode. No API keys are required.

1. Turn on **Share heart rate** in Google Health → Connections → Fitbit Air → Share heart rate → Get started.
2. In Air HUD's Workout tab, tap the antenna button → Find sensors → choose your Air. Grant Bluetooth permission.
3. Choose **Connect G2**. The G2 connection is experimental; close the Even app if it competes for the connection. Do not unpair/reset your devices as an initial troubleshooting step.
4. For running/walking, enable Outdoor GPS in Settings before starting. Grant location and motion access when prompted. The app continues an explicitly started location session in the background and shows the iOS location indicator.
5. Start a workout. Tap the G2 text to pause/resume, or swipe to switch Live/Summary. Use the phone to finish the workout. **Show on glasses** brings the HUD back after leaving its page.

For demo mode, turn on **Simulate sensor and workout data** in Settings, then start a demo workout. You can use it without any devices, or connect only the G2 to test rendering. Finish the current workout before switching data sources. Simulated sessions remain labeled in history.

## Validation

```sh
swift test
cd ios
xcodegen generate
xcodebuild -project AirHUD.xcodeproj -scheme AirHUD -sdk iphonesimulator \
  -destination 'generic/platform=iOS Simulator' -derivedDataPath DerivedData \
  CODE_SIGNING_ALLOWED=NO build
```

The unit tests cover truncated/invalid Bluetooth packets, sensor contact, zone boundaries, pause/resume accounting, duplicate/out-of-order readings, stale display values, serialization/recovery and GPS outliers. CI repeats these tests and compiles the full app on macOS.

See [docs/DEVICE_TESTING.md](docs/DEVICE_TESTING.md) for the real-device acceptance procedure. See [docs/VALIDATION.md](docs/VALIDATION.md) for checks actually run in this workspace.

## Background behavior and limitations

`bluetooth-central` background mode is declared. The Air central supports Core Bluetooth state restoration. The community G2 adapter does not yet restore its dual-arm session after process termination; reconnect G2 after relaunching Air HUD. Workout recovery pauses at the last saved checkpoint (up to roughly five seconds can be lost). Persistent G2 keepalives and display updates with a locked iPhone remain unverified. A background entitlement does not guarantee execution of arbitrary timers.

If a reading is older than five seconds, the display hides BPM and shows signal loss. Zone time accumulates only between measurements separated by at most five seconds. Average HR is a sample average; it is not weighted across signal gaps. Pace is active workout time divided by accepted iPhone GPS distance, and needs at least 20 meters before displaying. It can differ from Fitbit's calculations. Heart-rate zones use the configured maximum (default 185 BPM); set your own value in Settings.

Workouts are stored in the app's Documents folder, with iOS file protection after first device unlock. The app has no analytics or network server. Data is local to the app; normal iPhone device-backup behavior still applies.

## Project layout

| Path | Purpose |
|---|---|
| `Sources/AirHUDCore` | Platform-independent sensor parser, workout calculations and HUD formatting |
| `Tests/AirHUDCoreTests` | Executable Swift unit tests |
| `ios/App` | SwiftUI UI, Bluetooth sensor central, GPS/motion and session persistence |
| `ios/Vendor/OpenEvenSDK` | Pinned community G2 transport and protocol reference |
| `ios/project.yml` | XcodeGen iPhone project definition |
| `.github/workflows/ios.yml` | macOS unit-test and simulator-build checks |

The G2 integration is based on [OpenEvenSdk](https://github.com/Thepizzapie/OpenEvenSdk), commit `fa0522ea283744eaf345a788a9fee82a740afd08`. It is unofficial and uses the consumer firmware protocol. No enterprise firmware or license is required by this implementation. See [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md) for attribution and local changes. Air HUD is not affiliated with Google, Fitbit or Even Realities.
