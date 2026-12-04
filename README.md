# EMDuah personal apps

Native Android and macOS clients for EMDuah, with MediaVault wallpapers as the first feature. Both clients use the existing account and `/api/mobile/v1` API.

## Projects

- [`android/`](android/README.md) contains the Kotlin / Jetpack Compose Android application, Gradle wrapper, and Android documentation. Open this directory in Android Studio.
- [`macos/`](macos/README.md) contains the SwiftUI / AppKit Mac application and Xcode project. Open `macos/EMDuah.xcodeproj` in Xcode.

The Android project was moved intact into `android/`. Run its Gradle commands from that directory. Each platform owns its UI, credential storage, scheduling, and wallpaper integration. Authentication, MediaVault filters, and selection order share the backend API contract.

## Quick start

Android requires JDK 17 and Android SDK 35.

```sh
cd android
./gradlew :app:assembleDebug :app:testDebugUnitTest :app:lintDebug
```

Mac builds require Xcode 16 or later and run on macOS 13 or later. The test target requires macOS 14 or later with the installed Xcode test framework.

```sh
xcodebuild -project macos/EMDuah.xcodeproj -scheme EMDuah \
  -configuration Debug -derivedDataPath macos/build build
open macos/build/Build/Products/Debug/EMDuah.app
```

See each project's README for setup, behavior, validation, and platform limits.
