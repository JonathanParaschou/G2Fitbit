# Third-party notices

## OpenEvenSdk

- Author: Thepizzapie and contributors.
- Source: https://github.com/Thepizzapie/OpenEvenSdk
- Pinned commit: `fa0522ea283744eaf345a788a9fee82a740afd08`.
- Upstream declares the project MIT-licensed in its README. That declaration is preserved in `ios/Vendor/OpenEvenSDK/UPSTREAM_README.md`.
- Included files: `CRC16.swift`, `EvenHub.swift`, `G2Connection.swift`, `G2Protocol.swift`, `PROTOCOL.md`.

The protocol reference retains upstream credits to i-soxi/even-g2-protocol and Commute773/g2-kit-unofficial.

Local changes: G2 scan service filter; fresh-attempt teardown; cancellation and connection-generation guards; explicit display-error/acknowledgement timestamps; handling omitted create-success enums; disabled packet logging; cleanup of pending operations on disconnect; bounded, CRC-verified incoming frame assembly; checked protobuf parsing; a fragmentation boundary fix; conditional platform imports for wire tests; and an expression split needed by the Swift compiler. `G2Frame.swift` is an Air HUD addition. Image/teleprompter helpers are retained from upstream but Air HUD uses native text updates.

MIT License

Copyright (c) 2026 Thepizzapie and contributors

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.
