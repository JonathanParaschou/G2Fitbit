# Air HUD

A native iPhone prototype that reads live heart rate from Fitbit Air over Bluetooth and sends a workout display to Even Realities G2 glasses. Heart rate and the workout HUD run locally. The optional Spotify card uses Spotify's Web API.

## Included

- User-selected Bluetooth heart-rate sensor, 8/16-bit measurement parsing, sensor-contact handling, reconnect and stale-reading detection.
- Start, pause, resume and finish a workout. Active duration, average/minimum/maximum heart rate and measured time in zone.
- Optional iPhone GPS for outdoor running/walking distance and average active pace. Workout steps can come from Fitbit sync or the iPhone motion sensor.
- G2 HUD with heavy typography positioned at the outer edges, with tap/swipe controls and time in zone in workout history.
- Idle shows the local time and any available Fitbit daily steps. Starting a workout opens the Live display. Pausing keeps Workout mode active, and finishing returns the HUD to Idle.
- The Live graphics display plots a rolling minute of heart-rate readings beside BPM without joining gaps longer than five seconds.
- Google Health workout history via Apple Health, manual entries, and saved Air HUD monitoring sessions.
- Swift package unit tests and a macOS CI workflow that builds the iOS app.

This app records its own workout session. Starting it does not start a workout in Google Health. GPS filtering is tuned for running and walking. Fitbit steps arrive through Google Health's Apple Health export, on its sync schedule.

## Run on an iPhone

You need a Mac with Xcode 15 or later, an Apple signing account, and an iPhone on iOS 17 or later. Use a physical iPhone for Bluetooth testing.

Open `ios/AirHUD.xcodeproj` in Xcode. Keep the whole project folder together: the app links the local Swift package in its parent directory.

To regenerate the project after changing `ios/project.yml`:

```sh
brew install xcodegen
cd ios
xcodegen generate
open AirHUD.xcodeproj
```

In Xcode, choose the **AirHUD** target → **Signing & Capabilities**, select your Team and use a unique bundle identifier. Select your iPhone and run. If prompted on the phone, trust the developer and enable Developer Mode. No API keys are required.

1. Open **Share heart rate** in Google Health → Connections → Fitbit Air. Tap **Get started** and enable **Always visible** if shown. Wear the band snugly and confirm any iOS Bluetooth pairing prompt. If Air HUD subscribes but receives no data, restart sharing and tap **Retry sensor** in Air HUD. Use **Find sensors again** if you need to select the Fitbit from a fresh scan.
2. In Air HUD's **Devices** tab, tap **Find sensors** and choose your Air. Grant Bluetooth permission.
3. Wake the glasses and verify they show as connected in the Even Realities app. In **Devices**, choose **Connect G2**. Air HUD remembers both devices and reconnects automatically after setup. Tap **Disconnect** in **Devices** to stop reconnecting that device. Use **Retry HUD** in the Devices tab if the glasses fail to acknowledge the HUD.
4. Choose **Outdoor** for GPS or **Treadmill** for heart-rate monitoring and Fitbit-synced steps. Grant location or Motion & Fitness access when prompted. The app continues an explicitly started outdoor location session in the background and shows the iOS location indicator.
5. Tap **Start monitoring** on the Workout tab. Tap the G2 text to pause/resume, or swipe to switch Live/Summary. Use the phone to finish the workout. **Show HUD** in Devices brings the HUD back after leaving its page.

## Fitbit workout steps

In Google Health, open **Connections → Apps and services → Apple Health** and allow Google Health to write **Steps**. For Fitbit-only totals, leave Google Health's read access for Steps off and use the Fitbit Air as the step source in Google Health. In Air HUD, open **Settings → Data sources**, choose **Fitbit sync** and tap **Allow Fitbit step access**.

Air HUD reads step samples exported by Google Health and counts them during the active portions of workouts that use Fitbit sync. Samples crossing a workout boundary can be estimated from their overlap. The HUD labels available workout samples **Synced steps** and daily totals **Fitbit today**. Changes in Apple Health trigger a refresh while Air HUD is running. Choose **iPhone** as the outdoor step source for a live workout count while carrying the phone. HealthKit development signing requires an explicit bundle identifier with the HealthKit capability.

## Spotify Now Playing

1. Create a Web API app in the [Spotify Developer Dashboard](https://developer.spotify.com/dashboard). Development Mode requires the app owner to have Spotify Premium.
2. Register `dev.airhud.spotify://callback` as the app's redirect URI.
3. In Air HUD, open **Settings → Spotify**, enter the app's Client ID, and tap **Connect Spotify**. The permission screen requests read-only access to the current track.

The Workout tab shows the cover in color, song, artist, and album with a link to Spotify. The G2 graphic HUD centers the cover, song title, and artist near the top in Idle and Workout. Air HUD checks playback every 15 seconds while the app is in the foreground and during workouts for as long as iOS keeps the app running. Refresh tokens are kept in the iPhone's Keychain and can be removed with **Disconnect Spotify**. [Spotify artwork guidelines](https://developer.spotify.com/documentation/design)

## Treadmill workouts

Select **Treadmill** on the Workout tab. The dashboard and HUD show time, heart rate, and any workout steps that Fitbit has synced. Outdoor mode displays GPS distance and average pace.

## Workout history

In the Google Health app, connect **Apple Health** and enable **Exercise** under Write. In Air HUD, open **History → Connect Google Health** and allow Air HUD to read Workouts. Google Health entries appear as Apple Health receives them. When Air HUD monitored the same workout, History shows the monitoring metrics in the same entry. [Google Health and Apple Health sync](https://support.google.com/googlehealth/answer/17037331?hl=en-CA)

Use **+** to log a workout manually. Swipe a row or use **Edit** to delete entries from Air HUD. Deleting a synced entry hides it from Air HUD and keeps the original in Google Health.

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
