# Tamix IPTV · iPhone

The iPhone app is the same web app as Android, inside a Capacitor shell, with one native addition: a full-screen VLC player (MobileVLCKit), so live MPEG-TS channels and MKV films play as they do on Android.

- `TamixPlayerPlugin.swift` + `TamixPlayerViewController.swift`: the `TamixPlayer` plugin, the same contract as Android's (`libs/ui/playback/src/lib/native-android-player/native-player.types.ts`).
- `TamixVlcEngine.swift`: the app's only VLC player. Reusing it is what closes one connection before opening the next; never create a second one.
- `TamixStream.swift` + `TamixPlaybackRules.swift` + `TamixSignalClock.swift`: opening, reconnecting, why a stream stopped and how long a live signal may stay still (Android's `TamixSignalWatchdog` and `TamixSignalFlap` line for line). `TamixZapController.swift`: channel changes, answered by the web.
- `TamixPlayerScreen.swift`, `TamixLiveOverlay.swift`, `TamixPlayerUi.swift`, `TamixTrackOptions.swift`, `TamixPlayerGestures.swift`, `TamixPlayerText.swift`: views, gestures and texts (Spanish and English).
- `TamixPictureRule.swift`: which «Imagen» mode a stream gets (Foundation only; Android's `TamixPictureRule.java` line for line, tested there).
- `TamixDevicePlugin.swift`: `TamixDevice.info()` → `{ tv: false }`.
- `TamixNetPlugin.swift`: plain GETs for the web app, handed over as a file, with the exact URLSession error number (`native-http.ts`).
- `TamixKeyboard.swift`: the web view shrinks to the part above the keyboard, without its accessory bar (`native-keyboard.ts`).
- `MainViewController.swift`: registers the plugins (the storyboard points here) and sends a swipe from the left edge to the web app's layered Back (`tamix-swipe-back`).
- `prepare.rb`: turns the project `npx cap add ios` generates into Tamix's (files in the target, storyboard, http allowed, landscape and full screen, Tamix's icon from `AppIcon-1024.png`, `contentInset: never`, `pod 'MobileVLCKit'`).
- `AppIcon-1024.png`: the app icon, a copy of `apps/web/src/assets/icons/icon-1024.png` (opaque, as Apple requires).

## Build (free, no Mac)

The IPA is built by the `iPhone (IPA)` workflow of the public releases repository `alerl25/tamix-iptv-releases`, on GitHub's macOS runners. Public repositories use them at no cost. That repository holds a copy of this folder in `ios/native/`; copy it there when it changes.

1. Publish the release there with `Tamix-IPTV-<version>-web.zip`, the zipped `dist/apps/web` of the production build.
2. Run `gh workflow run ios.yml -R alerl25/tamix-iptv-releases -f version=<version>`.
3. The workflow builds on a simulator and keeps a screenshot as an artifact. It then builds the unsigned IPA and uploads `Tamix-IPTV-<version>-iOS.ipa` to the release.

## Install

The IPA is unsigned. Sideloadly (Windows or macOS, free) signs it with any Apple ID while installing it on the iPhone:

- With a free Apple ID the app lasts 7 days. Sideloadly's auto-refresh renews it while the PC is on and the iPhone is on the same Wi-Fi.
- With a paid developer account it lasts a year.

The in-app updater is Android and desktop only.
