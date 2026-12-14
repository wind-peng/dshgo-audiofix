# DshGoAudioFix

Runtime dylib that fixes the iOS voice-call crash in **dshgo / dsh-Go**:

```
-[AVAudioEngine connect:to:format:] -> AVAudioPlayerNodeImpl::SetOutputFormat
-> AUInterfaceBaseV3::SetFormat -> AVAE_RaiseException
-> uncaught NSException -> abort (EXC_CRASH / SIGABRT)
```

## Why it crashes

`app/ios/Runner/VoiceChannel.swift` connects the speech `AVAudioPlayerNode` to
`mainMixerNode` using the network TTS format (16 kHz, mono, Int16, interleaved):

```swift
engine.connect(player, to: engine.mainMixerNode, format: format)
```

Once `startCall` enables voice processing, the engine graph runs at the
hardware format (48 kHz, Float32, deinterleaved). `AVAudioEngine` does not
resample that player connection for you; the graph assertion raises an
Objective-C exception on the main thread and the process aborts. Every call
crashes because the format is hard-coded, not route dependent.

## What this dylib does

Pure Objective-C runtime swizzling, no substrate / no jailbreak dependency:

1. `-[AVAudioEngine connect:to:format:]` and
   `connect:to:fromBus:toBus:format:` — when the source is an
   `AVAudioPlayerNode`, the connection format is replaced with the
   destination's own output format, normalised to Float32 deinterleaved.
   The old player output is disconnected first so repeated `open()` calls
   cannot leave a stale format behind.
2. `-[AVAudioPlayerNode scheduleBuffer:...]` (all four variants) — incoming
   Int16/interleaved PCM is converted with `AVAudioConverter` into the
   player's actual output format before being scheduled.
3. Every hooked call is wrapped in `@try/@catch`; an unexpected AVAE assertion
   is logged instead of aborting the app.

Works while the app binary still contains the original buggy Swift code, so
no full IPA rebuild is needed.

## Build

GitHub Actions `macos-14` runner, `xcrun --sdk iphoneos clang`, arm64,
deployment target iOS 15.0. Output: `DshGoAudioFix.dylib`.

## Install (TrollStore)

Inject `DshGoAudioFix.dylib` into the dshgo app bundle with TrollFools
(TrollStore build), then launch the app. The dylib is already ad-hoc signed
with `ldid` in CI.

Console marker on load:

```
[DshGoAudioFix] loaded (connect=1/1 schedule=1/1/1/1)
[DshGoAudioFix] player connected 48000 Hz / 2 ch float32
```
