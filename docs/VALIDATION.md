# Validation performed

Environment: Windows workspace, Ubuntu 24.04 under WSL, Swift 6.0.3. Checked on November 28, 2026.

## Passed

- `swift test`: **19 tests passed, zero failures**. The platform-independent workout code and G2 wire code were compiled and executed.
- The wire tests include **2,103 payload/chunk combinations**, covering the boundary that previously crashed the upstream fragment builder. They verify round trips and checksums, malformed input, protobuf multi-byte tags and omitted success values.
- `swiftc -frontend -parse ios/App/*.swift ios/Vendor/OpenEvenSDK/*.swift`: Swift syntax validation of the full iOS source passed. This is a parse check, not an Apple SDK type check or app build.
- XcodeGen 2.44.1 built and ran under WSL, validated `ios/project.yml`, and generated `ios/AirHUD.xcodeproj`, its shared scheme and `Info.plist` successfully.
- Generated plist/scheme XML parsed successfully; source and notices-resource references were checked in the generated project.

## Requires a Mac and devices

- Full `xcodebuild` compilation against the iOS SDK. A macOS CI workflow is included but has not been run remotely.
- UI review in the iOS Simulator and on an iPhone.
- Actual Air pairing, G2 rendering, controls and acknowledgements.
- Locked-phone streaming, Bluetooth restoration, coexistence with the official apps, GPS/motion permissions and battery use.

No claim of end-to-end hardware validation is made. Follow [DEVICE_TESTING.md](DEVICE_TESTING.md) before relying on the prototype for a workout.
