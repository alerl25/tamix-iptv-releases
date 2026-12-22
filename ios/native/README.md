# Tamix IPTV · iPhone

The iPhone app is the same web app as Android, inside a Capacitor shell, with one native addition: a full-screen VLC player (MobileVLCKit), so live MPEG-TS channels and MKV films play as they do on Android.

- `TamixPlayerPlugin.swift` + `TamixPlayerViewController.swift`: the `TamixPlayer` plugin, the same contract as Android's (`libs/ui/playback/src/lib/native-android-player/native-player.types.ts`).
- `TamixVlcEngine.swift`: the app's VLC player. Reusing it is what closes one connection before opening the next. A second `VLCMediaPlayer` exists only for Picture in Picture (below) and the two never play at once: the engine stops one, waits for its `.stopped` (1.5 s at most) and only then opens the other.
- `TamixPipRules.swift`, `TamixPipBridge.h/.m`, `TamixPipController.swift`, `TamixPlayerPip.swift`, `TamixApp-Bridging-Header.h`: Picture in Picture (below).
- `TamixStream.swift` + `TamixPlaybackRules.swift` + `TamixSignalClock.swift`: opening, reconnecting, why a stream stopped and what to do when a live signal stops (the antifreeze, below). `TamixSignalProbe.swift` + `TamixSignalCheck.swift`: what a live address is before VLC opens it, and what VLC is told about each format. `TamixZapController.swift`: channel changes, answered by the web. `TamixSignalChoice.swift`: the signal picker's rules (below).
- `TamixPlayerScreen.swift`, `TamixLiveOverlay.swift`, `TamixPlayerUi.swift`, `TamixTrackOptions.swift`, `TamixPlayerGestures.swift`, `TamixPlayerText.swift`: views, gestures and texts (Spanish and English).
- `TamixPictureRule.swift`: which «Imagen» mode a stream gets (Foundation only; Android's `TamixPictureRule.java` line for line, tested there).
- `TamixDevicePlugin.swift`: `TamixDevice.info()` → `{ tv: false }`.
- `TamixNetPlugin.swift`: plain GETs for the web app, handed over as a file, with the exact URLSession error number (`native-http.ts`).
- `TamixKeyboard.swift`: the web view shrinks to the part above the keyboard, without its accessory bar (`native-keyboard.ts`).
- `MainViewController.swift`: registers the plugins (the storyboard points here) and sends a swipe from the left edge to the web app's layered Back (`tamix-swipe-back`).
- `prepare.rb`: turns the project `npx cap add ios` generates into Tamix's (files in the target, storyboard, http allowed, landscape and full screen, Tamix's icon from `AppIcon-1024.png`, `contentInset: never`, `pod 'MobileVLCKit'`).
- `AppIcon-1024.png`: the app icon, a copy of `apps/web/src/assets/icons/icon-1024.png` (opaque, as Apple requires).

## Live antifreeze

Measured on 22-dic-2026 with desktop libvlc 3.0.21 (the VLC inside MobileVLCKit 3.6.0) against a bench that repeats what the providers do: 10 s pieces, silences of up to 10.8 s, closed connections, dead servers, fillers. A stop is more than 0.4 s without a NEW picture (VLC paints the last one again every 80 ms, so its painted pictures prove nothing).

**Before VLC opens a channel** (`TamixSignalProbe`, rules in `TamixSignalCheck`): one GET without following the redirect, a bare TCP connection to the server it points to, and for a list the list itself. Then VLC gets the address of the end. VLC alone takes 25 s on a server that does not answer and plays a filler to its end. So a refusal is known at once, a server that accepts no connection in 4 s, a list closed with `ENDLIST` under 60 s («this channel is not broadcasting») at once. Servers that did not answer are remembered for 10 minutes, channels off the air for one minute (in both formats). The probe closes its connection before VLC opens: ONE connection at a time. For a `.ts` nothing of the stream itself is asked for.

**VLC's options** (`TamixLiveFormat.options`):

| | Option | Why |
|---|---|---|
| list | `adaptive-livedelay=60000`, `adaptive-maxbuffer=60000` | By default VLC keeps 15 s of a list and a provider's 20 s outage stopped it 11.5 s. With 60 s it keeps all the list offers (it starts about 40 s behind), and opens as fast |
| list | `network-caching=10000` | Has no effect on lists (their delay is fixed at 1 s); kept as it was |
| `.ts` | `network-caching=6000`, `prefetch-buffer-size=65536` (KiB) | The time VLC waits for the clock, not a size: with 10 s its counters go blind for 10 s and no stop is avoided. The 64 MB hold the whole first burst of a 26 Mbps channel |

`:http-continuous` stays off: with it VLC refreshes its counters every 1-4 s (0.40.3 cut every 2 s because of it).

**While it plays** (`TamixLiveRecovery` in `TamixSignalClock.swift`, every number in one place, Foundation only): there is one player and a reload throws away what VLC still holds, so nothing is touched while the picture moves. In a `.ts` VLC's counters stand still up to `network-caching` seconds with the picture going on (`blindSeconds`): that is not a stop either.

- The picture has stopped: a list gets 6 s, a `.ts` until the provider has been silent for 12 s, 25 s at most. Then the SAME signal again. A `.ts` silent for 12 s or more is left one second before its cache runs out (`lastSecond`).
- VLC says `.ended` (after its last picture; in a list also when ONE piece fails, which VLC never asks for again): the same signal at once, then after 1 and 3 s. Three times; 30 s of playing give them back.
- A `.ts` sent whole in its first 5 s that ends within 60 s is a filler: not reloaded.
- Sound for 8 s without one decoded picture, in a stream that announces one: the signal is told like a channel off the air (its other format carries the same picture), a radio is not.
- No picture in 10 s (20 s if bytes keep coming): given up without reloading it.
- HTTP errors: 4xx and 5xx before the first picture go to another signal at once; a 401 or 403 after one more try 3 s later (it may be the previous connection still counted); an account in use elsewhere waits, as before.
- Given up: another signal (`unavailable`, the web answers) or, alone, one more try and the failure on screen. Never a loop. `offAir: true` in `unavailable` says that asking for the other format of the same channel is useless.

What VLC cannot do with one player: open again and drop what was already shown. A connection the provider closes (or a piece that fails) is a stop of about a second.

Nothing of this shows on screen: it is logged as `[antifreeze]` and the `closed` event carries an `antifreeze` object (`stalls`, `stalledMs`, `reloads`, `switches`, `lostPictures`, `corruptedPackets`, `discontinuities`; libvlc may leave the last two at 0 outside stream output).

**What decodes what** (VLC 3.0.21 source): H.264 and HEVC progressive go to VideoToolbox (hardware; HEVC if the iPhone has it, any with iOS 17 does). Interlaced H.264 (1080i25) is decoded in software: VLC's VideoToolbox decoder gives it up on iOS because it cannot deinterlace there, and `deinterlace` is on by itself (VLC's default, mode `x`, 25 pictures a second). MPEG-2 is software too.

`tests/main.swift` checks these rules with an injected clock on a Mac, or with any Swift toolchain (command at the top of the file); it sits in a subfolder because `prepare.rb` adds every `*.swift` of this folder to the app.

## Picture in Picture

MobileVLCKit 3.6 (VLC 3.0.x) has no Picture in Picture API and exposes neither a layer nor the decoded pictures. So the PiP mode changes how a stream is drawn, not the engine:

- The viewer taps the PiP button of the player (shown only when `AVPictureInPictureController.isPictureInPictureSupported()` and libvlc gave the second player). The stream is reopened in the `.pip` render: `TamixPipBridge` (the only Objective-C file, the only place that touches libvlc's C API) makes a `libvlc_media_player_t` with `libvlc_media_player_new`, sets the video callbacks (`libvlc_video_set_callbacks`, `libvlc_video_set_format_callbacks`: libvlc's `vmem`, present in the MobileVLCKit binary) and wraps it in a `VLCMediaPlayer` (`initWithLibVLCInstance:andLibrary:`). VLC converts every picture to BGRA, at most 1280 wide (`TamixPipRules.targetSize`), into a pool of `CVPixelBuffer` (IOSurface).
- `TamixPipController` turns each buffer into a `CMSampleBuffer` (display immediately) for an `AVSampleBufferDisplayLayer` and hands that layer to `AVPictureInPictureController` (content source with a playback delegate). The window opens by itself once iOS finds the layer playing; leaving the app (`willResignActive`) tries to open it if the pictures already come to the layer. The app also needs `UIBackgroundModes: audio` (`prepare.rb`) and the `.playback` audio session (already set by `lifecycle.activateAudio`).
- A live channel is `requiresLinearPlayback` with an unbounded time range; its «pause» closes the connection (as an interruption of the sound does) and «play» opens it again. A film has its real range, a synced timebase and skips of ten seconds (`TamixPipRules.skipTarget`).
- One connection: the provider's account allows one, so the normal player and the PiP player are never open together (the handover above). The antifreeze counts the pictures the bridge delivered (`TamixPipRules.frames`) because VLC's own counter may not move when its pictures go to a callback.
- Tapping the window brings back the full-screen picture (normal render again); closing it closes the player and frees the connection. If the window does not open in 10 s the viewer is told («No se ha podido abrir la imagen en imagen») and the normal render comes back. In the background the stream is kept only while the window is on screen (or iOS is still opening it, 10 s at most).
- **By the gesture, like YouTube** (no button): while the normal render plays (`TamixPipRules.shouldArm`: playing, no failure, no zap or signal change on its way), the PiP layer is "armed": it sits UNDER VLC's view in the engine's surface (opaque VLC picture over it, so nothing on screen changes and the normal picture keeps its full quality) and is fed a tiny black picture (160 px wide, the video's shape) twice a second, with `canStartPictureInPictureAutomaticallyFromInline`. Swiping home from the bottom edge makes iOS open the window by itself (WWDC21 «What's new in AVKit», 10290; VLC 4 does the same with its sample-buffer layer, videolan/vlc MR 7183). At `willStartPictureInPicture` the stream moves to the `.pip` render through the usual handover (normal player stopped first, ≤1.5 s, then the PiP one opens: one connection), so the window is black until the first picture (handover + a second or two of opening). The app never starts PiP from `willResignActive` in the normal render: that one also comes for the Control Center or a call banner. `willStart` may come before `didEnterBackground` and `didStart` after it: while iOS opens the window the connection is kept (a 12 s background task); if it fails or never says, the connection is closed then, as without PiP. iOS's setting «Start PiP automatically» must be on. Nothing defers the system gestures (no `preferredScreenEdgesDeferringSystemGestures`), so one swipe is enough.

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
