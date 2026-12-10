# Tamix IPTV · iPhone

The iPhone app is the same web app as Android, inside a Capacitor shell, with one native addition: a full-screen VLC player (MobileVLCKit), so live MPEG-TS channels and MKV films play as they do on Android.

- `TamixPlayerPlugin.swift` + `TamixPlayerViewController.swift`: the `TamixPlayer` plugin, the same contract as Android's (`libs/ui/playback/src/lib/native-android-player/native-player.types.ts`).
- `TamixVlcEngine.swift`: the app's VLC player. Reusing it is what closes one connection before opening the next. A second `VLCMediaPlayer` exists only for Picture in Picture (below) and the two never play at once: the engine stops one, waits for its `.stopped` (1.5 s at most) and only then opens the other.
- `TamixPipRules.swift`, `TamixPipBridge.h/.m`, `TamixPipController.swift`, `TamixPlayerPip.swift`, `TamixApp-Bridging-Header.h`: Picture in Picture (below).
- `TamixStream.swift` + `TamixPlaybackRules.swift` + `TamixSignalClock.swift`: opening, reconnecting, why a stream stopped and what to do when a live signal stops (the antifreeze, below). `TamixZapController.swift`: channel changes, answered by the web. `TamixSignalChoice.swift`: the signal picker's rules (below).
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

## Picture in Picture

MobileVLCKit 3.6 (VLC 3.0.x) has no Picture in Picture API and exposes neither a layer nor the decoded pictures. So the PiP mode changes how a stream is drawn, not the engine:

- The viewer taps the PiP button of the player (shown only when `AVPictureInPictureController.isPictureInPictureSupported()` and libvlc gave the second player). The stream is reopened in the `.pip` render: `TamixPipBridge` (the only Objective-C file, the only place that touches libvlc's C API) makes a `libvlc_media_player_t` with `libvlc_media_player_new`, sets the video callbacks (`libvlc_video_set_callbacks`, `libvlc_video_set_format_callbacks`: libvlc's `vmem`, present in the MobileVLCKit binary) and wraps it in a `VLCMediaPlayer` (`initWithLibVLCInstance:andLibrary:`). VLC converts every picture to BGRA, at most 1280 wide (`TamixPipRules.targetSize`), into a pool of `CVPixelBuffer` (IOSurface).
- `TamixPipController` turns each buffer into a `CMSampleBuffer` (display immediately) for an `AVSampleBufferDisplayLayer` and hands that layer to `AVPictureInPictureController` (content source with a playback delegate). The window opens by itself once iOS finds the layer playing; leaving the app (`willResignActive`) tries to open it if the pictures already come to the layer. The app also needs `UIBackgroundModes: audio` (`prepare.rb`) and the `.playback` audio session (already set by `lifecycle.activateAudio`).
- A live channel is `requiresLinearPlayback` with an unbounded time range; its «pause» closes the connection (as an interruption of the sound does) and «play» opens it again. A film has its real range, a synced timebase and skips of ten seconds (`TamixPipRules.skipTarget`).
- One connection: the provider's account allows one, so the normal player and the PiP player are never open together (the handover above). The antifreeze counts the pictures the bridge delivered (`TamixPipRules.frames`) because VLC's own counter may not move when its pictures go to a callback.
- Tapping the window brings back the full-screen picture (normal render again); closing it closes the player and frees the connection. If the window does not open in 10 s the viewer is told («No se ha podido abrir la imagen en imagen») and the normal render comes back. In the background the stream is kept only while the window is on screen (or iOS is still opening it, 10 s at most).
- **By the gesture, like YouTube** (no button): while the normal render plays (`TamixPipRules.shouldArm`: playing, no failure, no zap or signal change on its way), the PiP layer is "armed": it sits UNDER VLC's view in the engine's surface (opaque VLC picture over it, so nothing on screen changes and the normal picture keeps its full quality) and is fed a tiny black picture (160 px wide, the video's shape) twice a second, with `canStartPictureInPictureAutomaticallyFromInline`. Swiping home from the bottom edge makes iOS open the window by itself (WWDC21 «What's new in AVKit», 10290; VLC 4 does the same with its sample-buffer layer, videolan/vlc MR 7183). At `willStartPictureInPicture` the stream moves to the `.pip` render through the usual handover (normal player stopped first, ≤1.5 s, then the PiP one opens: one connection), so the window is black until the first picture (handover + the live cache, 10-20 s at the current `network-caching`). The app never starts PiP from `willResignActive` in the normal render: that one also comes for the Control Center or a call banner. `willStart` may come before `didEnterBackground` and `didStart` after it: while iOS opens the window the connection is kept (a 12 s background task); if it fails or never says, the connection is closed then, as without PiP. iOS's setting «Start PiP automatically» must be on. Nothing defers the system gestures (no `preferredScreenEdgesDeferringSystemGestures`), so one swipe is enough.

What is checked: `tests/main.swift` (the rules), and the compile of every file against MobileVLCKit on the macOS runner (workflow `ios.yml`). What could NOT be checked without an iPhone: that the window opens and holds, that iOS accepts a layer covered by VLC's view as "inline and playing" (the log line `[pip] possible=` says it), the handover timing between the two players, the CPU and battery cost of the BGRA conversion, `videoSize` and the picture counters in this mode, and that the audio keeps going when the app is in the background.

## Signals

A live request may carry `signals` (`{ id, label, detail, active }`, texts already translated) and `signalsTitle`; every request brings them again, also one that `replaces` the session. With two or more (`TamixSignalRules`, `TamixSignalChoice.swift`) an antenna button shows first in the top bar (the row is pinned to the right, so the other buttons keep their place; the top bar is the only part that stays on the failure screen). It opens the options panel with one row per signal: label, detail under it, a check on the active one. Picking another sends `signal` `{ sessionId, id }` and then waits exactly like a zap (the connection closes, the screen stays, the next `play` replaces the session; `zapRejected` or 8 s without answer bring the current signal back, silently). Picking the active one on the failure screen tries it again. `unavailable` carries an extra `reason`: `empty` (the signal never showed a picture) or `cut` (it did, then dropped).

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
