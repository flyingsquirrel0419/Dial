# Dial for iPhone

An unsigned-IPA iOS port of Dial's first working slice: YouTube Music
search, streaming playback, queue, and lock-screen controls.

Built by GitHub Actions on every push to `iosApp/` — see
[`.github/workflows/ios.yml`](../.github/workflows/ios.yml). Each run
publishes two artifacts:

| Artifact | What it is |
|---|---|
| `Dial-unsigned-ipa` | The sideloadable `.ipa` (unsigned) |
| `Dial-xcarchive` | The raw archive, for signing with your own identity |

## Installing on an iPhone

The IPA is unsigned, so it needs a free re-sign at install time. Any of
these handle that:

- **AltStore / SideStore** — install the app, then open the IPA from it.
  Re-signs with your Apple ID; refresh every 7 days (free account limit).
- **Sideloadly** — desktop app; plug the phone in, drop the IPA on it.
- **Xcode** — open the `Dial-xcarchive` in Xcode's Devices window
  (Window → Devices and Simulators), or build from `iosApp/` directly.

## What works

- Search (YouTube videos filter — official uploads rank first)
- Streaming playback over AVPlayer (adaptive audio, HLS fallback)
- Queue with shuffle, repeat (off/all/one), jump-to-track, swipe delete
- Next-track prefetch so song transitions are seamless
- Lock-screen Now Playing with artwork and remote controls
- Background audio (UIBackgroundModes `audio`)

## How stream resolution works

The modern YouTube API blocks most clients without a PO token: the iOS
client answers "Precondition check failed", ANDROID gets a bot check, and
WEB returns SABR-only streams AVPlayer cannot play. The flow that still
works — the one yt-dlp uses — is implemented in
[`Dial/InnerTube.swift`](Dial/InnerTube.swift):

1. Fetch a `youtube.com/watch` page, pull its `VISITOR_DATA` (cached 1h).
2. Call `/youtubei/v1/player` as the **VISIONOS** client with that token.
3. Use the returned direct audio URL, falling back to the HLS manifest.

Search goes through the main youtube.com WEB client with the videos-only
filter: YouTube Music's own search returns podcast episodes for song
queries when signed out.

## Building yourself

```bash
brew install xcodegen
cd iosApp && xcodegen generate
open Dial-iOS.xcodeproj   # or: xcodebuild archive -scheme Dial ...
```

Requirements: Xcode 15+, iOS 16.0 deployment target.
