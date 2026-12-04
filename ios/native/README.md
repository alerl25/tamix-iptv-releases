# Tamix IPTV · iPhone

The iPhone app is the same web app as Android, inside a Capacitor shell, with one native addition: a full-screen VLC player (MobileVLCKit), so live MPEG-TS channels and MKV films play as they do on Android.

- `TamixPlayerPlugin.swift` + `TamixPlayerViewController.swift`: the `TamixPlayer` plugin, the same contract as Android's (`libs/ui/playback/src/lib/native-android-player/native-player.types.ts`).
- `TamixVlcEngine.swift`: the app's only VLC player. Reusing it is what closes one connection before opening the next; never create a second one.
- `TamixStream.swift` + `TamixPlaybackRules.swift` + `TamixSignalClock.swift`: opening, reconnecting, why a stream stopped and what to do when a live signal stops (the antifreeze, below). `TamixZapController.swift`: channel changes, answered by the web.
- `TamixPlayerScreen.swift`, `TamixLiveOverlay.swift`, `TamixPlayerUi.swift`, `TamixTrackOptions.swift`, `TamixPlayerGestures.swift`, `TamixPlayerText.swift`: views, gestures and texts (Spanish and English).
- `TamixPictureRule.swift`: which «Imagen» mode a stream gets (Foundation only; Android's `TamixPictureRule.java` line for line, tested there).
- `TamixDevicePlugin.swift`: `TamixDevice.info()` → `{ tv: false }`.
- `TamixNetPlugin.swift`: plain GETs for the web app, handed over as a file, with the exact URLSession error number (`native-http.ts`).
- `TamixKeyboard.swift`: the web view shrinks to the part above the keyboard, without its accessory bar (`native-keyboard.ts`).
- `MainViewController.swift`: registers the plugins (the storyboard points here) and sends a swipe from the left edge to the web app's layered Back (`tamix-swipe-back`).
- `prepare.rb`: turns the project `npx cap add ios` generates into Tamix's (files in the target, storyboard, http allowed, landscape and full screen, Tamix's icon from `AppIcon-1024.png`, `contentInset: never`, `pod 'MobileVLCKit'`).
- `AppIcon-1024.png`: the app icon, a copy of `apps/web/src/assets/icons/icon-1024.png` (opaque, as Apple requires).

## Live antifreeze

A live channel that stops (no new time, no new pictures: VLC's `statistics`) is not given up on at the first cut. `TamixLiveRecovery` (in `TamixSignalClock.swift`, Foundation only, every number in one place) goes through levels, the same as the web's `LiveSignalWatchdog` and Android's `TamixSignalWatchdog`: under 2 s nothing; at 2 s a nudge (play again); at 5 s, or when the server closes the stream (VLC `.ended`, which a live channel never does by itself) or VLC says error, the SAME signal again with its connection closed first, after 0.5 / 1 / 2 s, three times; only if those do not hold, another signal (the web is told) or the slow retries and the failure that were already there. A refusal of the provider (HTTP 404, 5xx) goes to the other signal at once. Before the first picture: one reload after 7 s of silence, and 2 s of silence after it, the signal is given up (about 10 s). The reload budget comes back after 30 s of playing.

The buffer is adaptive: `network-caching` of live channels is 10 / 15 / 20 s (levels 0 / 1 / 2), from the first opening (the start can take up to the cache; `quickStartCachingMs` is 0, a small value there trades that for an unprotected first stretch). Two stops within 60 s, or the second reload of a channel, raise it for the next load; 5 minutes of playing without a stop lower it. The level is remembered in memory for the run of the app.

The picture is never reloaded while VLC's cache still serves it. VLC 3.0.x only says `.ended` after its decoders have emptied, and live channels do NOT get `:http-continuous` (`httpContinuous`, off since 0.40.4): with it VLC 3.0.x refreshes its time and picture counters only every 1-4 s (0.3 s without it), which this watchdog read as a stop every 2 s. When the server closes the connection, VLC says `.ended` and the app reloads (level 3). A stop whose data keeps arriving is VLC refilling its cache and is left alone up to the cache plus 10 s. When a reload is needed (the picture had already stopped) the first one of a series asks for the full level too (`reloadCachingMs`, 0 = full; a smaller value brings the picture back sooner but leaves a short cushion for the next gap). `clock-jitter` stays at VLC's 5000 (`clockJitterMs`): a late PCR within that margin flushes the cache and rebuffers, beyond it the clock only resets, so a bigger margin sends more of them to the flushing branch. Changing the playback rate to rebuild a cache is not done: VLC 3.0.x accepts it in this mode (it rescales timestamps), but VLC does not tell how full its cache is and a slower picture is a visible change, so it would be blind.

Nothing of this shows on screen: it is logged as `[antifreeze]` and the `closed` event carries an `antifreeze` object (`stalls`, `stalledMs`, `pushes`, `reloads`, `switches`, `bufferLevel`, `lostPictures`, `corruptedPackets`, `discontinuities`; libvlc may leave the last two at 0 outside stream output).

It could not be built or run on the machine that wrote it (no Swift). `tests/main.swift` checks `TamixLiveRecovery` on a Mac, or with any Swift toolchain (command at the top of the file); it sits in a subfolder because `prepare.rb` adds every `*.swift` of this folder to the app.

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
