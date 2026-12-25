# AGENTS.md

Run core tests:

    swift test

Build the complete app (required for UI/app changes; `swift test` only covers `RadixCore`):

    xcodebuild -project Radix.xcodeproj -scheme Radix \
      -configuration Debug -destination 'platform=macOS' \
      -derivedDataPath .build/xcode-derived-data build

For manual UI testing, stop other instances and launch `.build/xcode-derived-data/Build/Products/Debug/Radix.app` directly (never target `Radix` or `com.colinkim.Radix`).

Any test program that renders Radix views (benchmarks, screenshots, image comparisons) must record the same SDK as the app, or macOS gives it the pre-macOS 26 design and the results are not about the real app. SwiftPM records the minimum version (14.0) instead. Fix each binary before running it, and check it:

    vtool -set-build-version macos 14.0 "$(xcrun --show-sdk-version)" -replace -output Bench.fixed Bench
    codesign -f -s - Bench.fixed
    vtool -show-build Bench.fixed   # sdk must match Radix.app, not 14.0

Users on macOS 14 and 15 see the older design, so check that one as well, and say which design a result comes from.
