# EMDuah for Mac

A native SwiftUI application for macOS 13+, using AppKit to apply MediaVault still images to desktop wallpaper. It shares the Android app's account, session endpoints, filter options, private media downloads, and stable shuffle contract.

## Build and run

Open `EMDuah.xcodeproj`, select the EMDuah scheme, and run on My Mac. Xcode 16+ is required by the project format. No external packages or project generator are required.

From the repository root, build and launch a local development copy.

```sh
xcodebuild -project macos/EMDuah.xcodeproj -scheme EMDuah \
  -configuration Debug -derivedDataPath macos/build build
open macos/build/Build/Products/Debug/EMDuah.app
```

Local builds use ad-hoc signing. For a persistent installed copy, set your Apple development team and signing identity in the target's Signing & Capabilities settings, build the app, and copy it to Applications before enabling launch at login. Distribution to other Macs requires the appropriate signing and notarization workflow. Signing credentials and team IDs are local configuration.

## Using the app

Sign in with your existing verified account. The default server is `https://mediavault.emduah.xyz`. The Mac creates its own session named **EMDuah Mac**. Configure wallpapers from Home or Wallpapers, then start rotation. Manual **Next** works while automatic rotation is paused.

- Home shows the current wallpaper and rotation status. Wallpapers contains the preview and configuration summary. In Configure → Display, choose Dynamic, Fill (Cover), Fit (Contain), Center, or Tile. Dynamic chooses a layout for each display. It tiles small images, centers images close to the display's pixel size, fills when cropping would remove at most 15% of the image, and fits the rest. A layout change applies to the current image while the app fetches the replacement. Tile repeats the image at its prepared pixel size for each connected display.
- Configure includes bucket, ordering, minimum rating, path search, modified date range, favorites, tag, category, directory, shuffle seed, additional MediaVault JSON filters, interval and download cap.
- Intervals range from 1 minute to 7 days. The default is 20 minutes and a 120 MiB per-image download cap.
- Account includes signed-in devices, remote revocation, sign-out, and optional launch at login. Password recovery opens the server's canonical web flow. Passwords are cleared from the form on submission and are never saved.
- The menu bar provides Next, Start/Pause, Open, and Quit. Closing the window leaves the menu bar app running. Quitting stops rotation. Opening the app again resumes its saved schedule, and waking an overdue Mac requests one update.

Failed updates retain the previous wallpaper and cursor. Automatic retries back off from 30 seconds to a maximum of 15 minutes. Rotation uses any available internet connection. Downloads pause if the connection is lost.

Saving changes requests a wallpaper immediately, even if automatic rotation is paused. If offline, the request runs when the connection returns. Automatic rotation keeps its running or paused state, and an active interval restarts after a successful update. Changing selection filters starts a new pass.

## macOS wallpaper behavior

The first version applies one still image to the active desktop on each currently connected display through `NSWorkspace.setDesktopImageURL`. Images are oriented and converted to JPEG with a maximum dimension of 8192 pixels. New displays join on the next update. Desktop Spaces behavior depends on macOS wallpaper settings. Apple's public API does not offer applying wallpaper to every Space.

Live video wallpaper, independently managed lock-screen wallpaper, and Android's minimum home/lock visit counts require further platform investigation. This version offers desktop still-image rotation.

Applied images are retained in `~/Library/Application Support/com.emduah.personal.mac/` because inactive Spaces may still reference previous files. The download cap applies to each original download. Applied-image storage can grow over time. Temporary originals are removed after an update. Keep images used by your desktops when cleaning this directory.

## Sessions and local data

Access and refresh credentials are saved together in macOS Keychain under `com.emduah.personal.mac`. An authenticated request that encounters expiry renews the pair, saves it, and retries. Authenticated actions are serialized to prevent refresh races. Revoked or expired refresh credentials return the app to sign-in and pause rotation.

HTTPS is required. API and storage sessions reject redirects. Downloads use a separate ephemeral session with no account Authorization header or cookies. The streaming limit covers responses with missing Content-Length. Settings and current sequence position are written atomically to `state.json`, separately from credentials, in the application support directory. That directory is excluded from backup.

The API must implement the seeded-shuffle contract used by Android, including `after_id` and the echoed `seed`. The Mac reports a contract mismatch before downloading an incompatible response. The repository's backend notes describe a pending deployment, which must be checked against production using an authenticated account.

## Validation

Run from the repository root on macOS 14+.

```sh
xcodebuild -project macos/EMDuah.xcodeproj -scheme EMDuah \
  -configuration Debug -derivedDataPath macos/build \
  -destination 'platform=macOS,arch=arm64' test
```

Use `arch=x86_64` on an Intel Mac. Tests isolate Keychain entries, settings directories, and HTTP fixtures. They cover origin restrictions, filter protection and rating expansion, date/size limits, saved schedules/cursors, bounded image conversion, token renewal and revocation, shuffle compatibility, credential isolation on media downloads, unknown-length download caps, network changes, and redirect rejection. Tests do not change the real desktop wallpaper.

The app reached signed-in configuration and loaded private filter options during manual use. Actual wallpaper application, seeded shuffle deployment, external display/Spaces behavior, and launch-at-login approval still need end-to-end verification on the target Mac.
