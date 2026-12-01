# AirPlay video: the constraint, the design, and what was built

Written against `feat/cast-landing-4` (`3379ea4`). Claims about this branch name the file and
type they were read from; claims about iOS name the API. Nothing here was run on a device —
the parts that need a bench are marked **bench**.

## The constraint that decides everything

AirPlay has two unrelated halves.

- **Audio** is a route of the shared `AVAudioSession`. Any app can take it, and this branch
  already does: `PlayerAudioSession.activate()` sets `.playback` / `.moviePlayback`, and
  `airPlayOutputName()` reads `currentRoute.outputs.first { $0.portType == .airPlay }`.
- **Video** is external playback of an `AVPlayer` — `allowsExternalPlayback`, or an
  `AVPlayerViewController` / `WKWebView` underneath one. There is no
  `AVSampleBufferDisplayLayer` path: a layer that draws sample buffers has no route to hand
  anything to. That is exactly streamyfin#700 ("it just shares screen"), and why #353 was
  closed in favour of the VLC PiP work.

So AirPlay cannot be a remote target, and cannot run on mpv:

- `RemoteTargetHub` reaches receivers through `TargetPort`, whose contract is
  `devices() -> [TargetDevice]` then `connect(id)`. AirPlay has no such list — no API
  enumerates routes, and `AVRoutePickerView` is the only way to show them. AirPlay therefore
  stays out of `RemoteTargetKind`, `RemoteTargetMachine` and `CastEngine`; the `"airplay"`
  member of that union remains a placeholder.
- The picture leaves the phone only while an `AVPlayer` holds the item, so the player has to
  change engines for as long as the route holds it.

The console already knows an engine can have no screen: `isRemoteEngine(_:)` and
`ChromeCapabilities.of(isRemote:)` (`PlayerEngineProtocols.swift`,
`NativePlayer/ChromeCapabilities.swift`) drop zoom, brightness, the decoder rows, technical
info and PiP for one — the shape `CastEngine` has.

## The design that was built

**A second engine inside the same session.** Not a second session: the phone keeps the clock,
 the pause, the seek and the position while the picture is on the route, so the chrome,
 the JS session reporting and the `NativePlayerSession` teardown all stay as they are. No
 `NativeEngineKind` change and no second presentation.

One JS seam, and only for the stream:

- A route needs a source an `AVPlayer` can open, which is not the source mpv negotiated. A
  picked route therefore emits `onAirPlayStreamRequested`, JS negotiates once with the AirPlay
  device profile and answers with `startAirPlay`; an unanswered request leaves the phone
  playing exactly where it was, so a build without the listener degrades to today's
  behaviour rather than to a muted player. The profile asks for what an AVPlayer opens
  (MP4/MOV/HLS, H.264/HEVC) and lets the server direct-play when the file fits and transcode
  only when it does not, so a 4K HEVC release stays 4K and nothing is transcoded gratuitously.

Three new files, two seams.

### `AirPlay/AirPlayEngine.swift` — `ChromeEngine`, no screen

An `AVPlayer` + `AVPlayerItem` behind the same faces mpv implements. It does **not** adopt
`RenderingEngine`: that protocol's `displayLayer` is an `AVSampleBufferDisplayLayer`
(`PlayerEngineProtocols.swift`), which an AVPlayer cannot provide, and widening it would drag
PiP, subtitle layout and both hosts along for nothing.

- `allowsExternalPlayback = true`, `automaticallyWaitsToMinimizeStalling = true`; the item's
  `externalMetadata` carries the title and the second line, because an Apple TV's own plate
  reads the item, not `MPNowPlayingInfoCenter`.
- Progress from one periodic observer at 0.25 s, with `loadedTimeRanges` as the cache figure;
  state from KVO on `timeControlStatus` and `AVPlayerItem.status`, and
  `AVPlayerItemDidPlayToEndTime` for the end.
- Tracks from `AVMediaSelectionGroup` (legible and audible), numbered from 1 the way the
  bridge numbers mpv's; a sidecar subtitle file is refused and logged, because an AVPlayer
  cannot attach one.
- Remote commands are added as targets of its own and removed by target, never with
  `removeTarget(nil)` — mpv's own targets have to survive for the return. `MPNowPlayingInfoCenter`
  is written on every progress tick and cleared on destroy.
- `setAudioDelay`, `setVolumeBoost`, `setDialogueBoost` and `setMonoDownmix` are silent
  no-ops: those are mpv's filter chain, and the session re-applies them to the local engine
  when the picture comes back.

### `AirPlay/AirPlayHandoff.swift` — the decision, pure

A picked route does not say what it can carry: a HomePod, a speaker group and an Apple TV all
arrive as one AirPlay output, and no API answers whether a route has a screen. **The picture
is the answer.** The engine loads the item, plays it muted, and only
`isExternalPlaybackActive` commits the hand-off. A 2 s window bounds the wait
(`confirmWindowMs`) so an audio-only route gives the phone its sound back instead of leaving
the player muted forever.

`AirPlayHandoff` holds those rules as values: `began`, `externalPlayback(_:)`,
`windowElapsed`, `routeLost`, returning `Step.none / .commit / .refuse(reason) / .end`. It
imports nothing, so `scripts/ios/test-airplay.sh` compiles it with `swiftc` alone and runs
`tests/native/AirPlayHandoffTests.swift`: a route that shows the picture commits before the
window; one that never does is refused, and a late activation after the refusal is ignored;
a committed route that leaves ends; a route lost while pending is refused rather than ended; a
late window after a commit takes nothing away.

### `AirPlay/AirPlayFollower.swift` — the route

Observes `AVAudioSession.routeChangeNotification` and reads the route through
`PlayerAudioSession.shared.airPlayOutputName`, reporting an output appearing and the app
leaving it. `AVRoutePickerView` in the sheet stays the only way to pick a route.

### The two seams

- `NativePlayerSession`: `engine` became `var`, plus `localEngine` (the engine it was built
  with, nil for one without a screen), `currentConfig`, and `followAirPlay()`. A hand-off
  loads the AVPlayer at the view model's position; `commitAirPlay` calls `destroy()` on the
  local engine — not `shutdown()`, which tears the audio session down and would drop the
  route — and `abandonAirPlay` / `returnFromAirPlay` put the local engine back, the second at
  the AVPlayer's position and with its play state. `startStream` gained
  `startPositionOverride` and `autoplayOverride` for exactly that. `dismiss` and
  `teardownImmediately` stop the follower and destroy the router player.
- `NativePlayerViewController`: `engine` became `var` and gained `replaceEngine(_:)`, which
  detaches the old layer and attaches the new engine's, laid out as `viewDidLoad` does. An
  engine without a screen leaves the container black, as before the first one.

## What is offered, and what is refused

- **Headers.** `AVURLAsset`'s header key is not public API, and the only headers the app adds
  are `MediaSource.RequiredHttpHeaders` (`utils/jellyfin/media/getStreamUrl.ts`, applied in
  `buildNativePlayerConfig.ts`) — what a Jellyfin server answers when it sits behind a proxy
  that demands them. `airPlayStreamFrom` refuses such a source (the Apple TV fetches the
  stream, so it would be refused there), and `AirPlayEngine.canTake` is the last guard.
- **Everything else is the platform's answer.** The negotiated source may still fail
  (`AVPlayerItem.status == .failed`), and the same refusal path gives the local engine back.
  `preferredPeakBitRate` and `preferredMaximumResolution` are deliberately never set: the
  Apple TV pulls the master playlist and picks a rung itself.
- **A download** (`negotiableStream` false) has no server to negotiate with, so it is only
  offered as it is.
- **SyncPlay** is skipped: a group owns playback, as the Cast hand-off already decides.
- **The RN-embedded player** (`MpvPlayerView`) has its own engine and no native chrome, so it
  gets no hand-off. Same scope as the Cast work.

## Sidecars, Live TV and downloads

Researched against Jellyfin's subtitle and live-stream code and against AVFoundation's behaviour.
One of the three fits the profile as it stands, one needs a handshake the player does not have,
and one cannot work at all.

### External subtitle sidecars — fits, as HLS renditions

`SubtitleDeliveryMethod` has an `Hls` member: serve the subtitles as a separate HLS stream.
`DynamicHlsHelper` adds a `SUBTITLES=subs` group with one `EXT-X-MEDIA` entry per text stream when
the delivery method is `Hls` (`EnableSubtitlesInManifest` also turns it on), and AVFoundation
exposes those entries as a legible `AVMediaSelectionGroup` — the one shape that travels with
external playback, so the rendition is selected and drawn on the Apple TV rather than on the
phone. A host-drawn overlay cannot: the AirPlay and PiP paths composite only the AVPlayer's own
output (AetherEngine renders every text track as an HLS rendition for exactly this reason).

The AirPlay profile therefore advertises `SubtitleProfiles: [{ Format: vtt, Method: Hls }]`, and
`resolveAirPlayStream` forwards the chosen `subtitleStreamIndex`. Sidecars (SRT, ASS, VTT) are
extracted and converted to WebVTT server-side; the phone attaches nothing.

Two limits, both real. Image subtitles — PGS, VobSub — can only be burned in (`Method: Encode`),
which transcodes a stream that is otherwise a copy and cannot be toggled once it starts, so a
bitmap track is not offered on a route at all. And Jellyfin's `X-TIMESTAMP-MAP` assumes TS PTS:
with fMP4 segments every HLS subtitle renders about ten seconds late (jellyfin#16647), which the
profile avoids by transcoding into `ts` rather than by a client workaround.

### Live TV — needs a session handshake the player does not have

Live channels open with `POST /LiveStreams/Open` (auto-open), which claims a tuner and answers a
`live.m3u8`, and are released with `POST /LiveStreams/Close?LiveStreamId=`, or with
`DELETE /Videos/ActiveEncodings` to stop an encoding outright. An AVPlayer plays that
`live.m3u8`, and the Apple TV fetches it from the server like any other HLS stream, so the
hand-off itself is sound; the profile's `hls` direct-play entry and its `ts` transcode container
both fit a live stream.

What does not fit: the route's negotiation is a second stream the phone opens, and nothing tells
JS when the route ends — the hand-off ends natively, when external playback is lost or the local
engine takes over. A live stream opened for the route would leak its tuner until the server times
it out, and the native side cannot close it, because the API call is JS's. So
`resolveAirPlayStream` passes `autoOpenLiveStream: false` and a live channel yields no source:
the route keeps the audio, which is where it started. Implementing it means carrying the route's
own `liveStreamId` back through `startAirPlay`, closing it from the provider when the engine
reports the hand-off ended, and reopening one on the return.

### Offline downloads — cannot work

AirPlay video is not the phone sending frames: the receiver fetches the URL itself. A file on the
phone's disk has no URL a television can fetch, and AVFoundation refuses the hand-off outright —
`externalPlaybackNotSupportedForAsset` (`-11870`). A downloaded HLS playlist cannot be played
from the filesystem either: HLS does not read from the local filesystem at all (Apple's Media
Engineer, forum 69357). The shapes that would work are an HTTP server on the phone exposing the
file to the LAN, or a download-and-upload pipeline, and neither belongs here.

`negotiableStream: false` therefore keeps a route off a download, and the sound still follows it.
That is a fail by design, not a gap to close later.

## Tests

- `tests/native/AirPlayHandoffTests.swift` + `scripts/ios/test-airplay.sh`, picked up by
  `run-native-checks.sh`'s glob and therefore by `native-tests.yml` (`macos-26`).
- No JS test: no JS changed.

## What still needs a bench

- Whether `isExternalPlaybackActive` arrives within the 2 s window on a HomePod-and-Apple-TV
  pair, and whether the window needs to be longer on a slow first segment.
- Whether the Apple TV fetches the gateway URL itself (it should: the phone hands a public
  URL), and what the first ten seconds cost.
- Whether the route's remote controls reach `MPRemoteCommandCenter` while the picture is
  external, or whether the Apple TV talks to the AVPlayer directly.
- Whether the re-buffer on the return is visible enough to want a notice.
- Subtitle renditions actually present in each manifest this app feeds the player.

## Rejected, and why

- **Screen mirroring.** Not hand-off: no remote control, no clean aspect, and it is what #700
  complains about.
- **A new presented session with `NativeEngineKind`.** Reuses `presentPlayer`, but costs a
  dismiss and a re-present per switch, loses the chrome state and the session reporting, and
  puts the decision in the 2,600-line JS provider. The swap keeps all of it.
- **Widening `RenderingEngine.displayLayer` to `CALayer`.** Touches PiP, both hosts and the
  layer geometry to express something the codebase already expresses: an engine without a
  screen.
- **Extending `RemoteTargetKind` / `TargetPort`.** No ids, no discovery, no session
  lifecycle; it would invert the hub's contract to fit a picker.
- **AVPlayer for everything.** mpv is why the app plays what it plays; AVPlayer is the bridge
  to the TV for the minutes it holds the picture.
