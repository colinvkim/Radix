# AGENTS.md

Run core tests:

    swift test

Build the complete app (required for UI/app changes; `swift test` only covers `RadixCore`):

    xcodebuild -project Radix.xcodeproj -scheme Radix \
      -configuration Debug -destination 'platform=macOS' \
      -derivedDataPath .build/xcode-derived-data build

For manual UI testing, stop other instances and launch `.build/xcode-derived-data/Build/Products/Debug/Radix.app` directly (never target `Radix` or `com.colinkim.Radix`).
