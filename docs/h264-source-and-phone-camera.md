# H.264 source abstraction & phone-camera integration

This document covers the `H264Source` design introduced in `lib/server/` and
the practical gotchas you must respect when wiring a live phone-camera
encoder into `RtspServer`.

## Overview

`RtspServer` no longer cares where H.264 access units come from. It consumes
an `H264Source`:

```
abstract class H264Source {
  Uint8List get sps;
  Uint8List get pps;
  Stream<AccessUnit> get accessUnits;   // broadcast
  AccessUnit? get latestKeyframe;
  void requestKeyframe();
  Future<void> start();
  Future<void> stop();
}
```

Two implementations ship in-tree:

| Source | File | Purpose |
| --- | --- | --- |
| `FileH264Source` | `lib/server/file_h264_source.dart` | Loops a raw Annex-B file at a fixed FPS. Drop-in replacement for the previous file-based server. |
| `NativeCameraH264Source` | `lib/server/native_camera_source.dart` | Pure-Dart facade fed by a platform encoder (`MediaCodec` / `VideoToolbox`) over a `MethodChannel`/`EventChannel`. |

Wiring:

```dart
final source = FileH264Source(path: 'sample.h264', frameRate: 25);
// or:
final source = NativeCameraH264Source(
  onRequestKeyframe: () => MethodChannel('dart_rtsp/encoder').invokeMethod('idr'),
);

final server = RtspServer(source: source, port: 8554);
await server.start();
```

## Why an abstraction at all

The original `RtspServer` owned the file path, the frame timer, and a circular
index over preloaded access units. That bakes three assumptions that don't
hold for live capture:

1. Frames arrive at exactly `1/fps` intervals (they don't; jitter is real).
2. All access units are known up front (they aren't; the encoder produces them
   on the fly).
3. SPS/PPS are immutable (they aren't; resolution / bitrate changes re-emit
   them).

The `H264Source` interface inverts the relationship: the *source* decides
when an access unit exists and what its presentation timestamp is; the
server's job shrinks to packetization, sequencing, and transport.

## Design points worth pinning down

### 1. SDP must reflect the live SPS/PPS

`RtspServer.start()` awaits `source.start()` *before* building SDP. For
`NativeCameraH264Source`, `start()` does not complete until the first event
from the encoder carries both SPS and PPS. If you let clients `DESCRIBE`
before that, you'd send wrong `sprop-parameter-sets`; Wireshark would look
fine but the decoder wouldn't recover from a mid-stream resolution change.

### 2. Marker bit semantics

The RTP marker bit means **end of access unit**, not end of NAL unit.
`_RtspSession._emit` sets `marker: i == au.nalus.length - 1`. Keep it that
way; flipping this is a common refactor regression that produces glitchy
playback only at the AU boundary.

### 3. MTU / FU-A threshold

`RtpH264Packetizer.maxPayload` defaults to 1400 bytes. That's a safe choice
for typical Ethernet/IPv4 paths and leaves headroom for IP+UDP+RTP headers.
Live keyframes from a phone are routinely 50–200 KB and will fragment into
40–150 FU-A packets each — that is expected, not a bug. Do not raise the
threshold above your real path MTU or you'll silently drop keyframes on
UDP.

### 4. Backpressure on TCP-interleaved clients

`socket.add` is fire-and-forget; a slow TCP client can stall the local send
buffer. Because `accessUnits` is a broadcast stream, every subscriber sees
every AU at the same time, so one stalled TCP client does **not** stall the
encoder — but its own queue grows unbounded. Mitigations, in order of
effort:

- Wrap the socket in a paced writer and drop non-keyframe AUs when its
  queue exceeds N frames.
- Coalesce: only retain the most recent IDR + the in-progress GOP in the
  client's send queue.
- Hang up the client after a backlog threshold; let it reconnect.

### 5. Clock domain conversion

Native encoders give microseconds; RTP timestamps are 32-bit 90 kHz ticks.
The session does:

```dart
final relUs = au.pts.inMicroseconds - _ptsEpochUs!;
final ts = (_baseTimestamp + (relUs * server.clockRate) ~/ 1000000) & 0xFFFFFFFF;
```

Multiply *then* divide (so you don't lose precision on small intervals),
and mask with `0xFFFFFFFF` to wrap the 32-bit RTP timestamp. The epoch is
captured per-session on first AU so each client's timeline starts at
`_baseTimestamp`.

### 6. Keyframe-on-demand

Each `PLAY` calls `source.requestKeyframe()`. For `FileH264Source` it's a
no-op; for `NativeCameraH264Source` you forward it to the encoder:

- **Android**: `MediaCodec.setParameters(Bundle().apply { putInt(PARAMETER_KEY_REQUEST_SYNC_FRAME, 0) })`
- **iOS**: `VTCompressionSessionEncodeFrame` with `kVTEncodeFrameOptionKey_ForceKeyFrame`

`latestKeyframe` is also emitted to the new client immediately so playback
starts within milliseconds rather than after a full GOP wait.

## Platform-side requirements

The `NativeCameraH264Source` consumes events shaped like:

```
{
  'sps':      Uint8List?,      // present on first event, on resolution/bitrate change
  'pps':      Uint8List?,
  'nalus':    List<Uint8List>, // bare NALs (no Annex-B start codes), AU order
  'ptsUs':    int,             // monotonic microseconds
  'keyframe': bool,
}
```

### Android (Kotlin)

- `MediaCodec` configured for `MIMETYPE_VIDEO_AVC` with:
  - `KEY_BIT_RATE`, `KEY_FRAME_RATE` to taste
  - `KEY_I_FRAME_INTERVAL = 1` (1s GOP — friendly to late-joiners)
  - **`KEY_PREPEND_HEADER_TO_SYNC_FRAMES = 1`** so SPS+PPS ship in front of every IDR
- Feed via `MediaCodec.createInputSurface()` from `Camera2` / CameraX.
- For each output buffer:
  - Split on `0x000001` / `0x00000001` start codes → `List<Uint8List>`
  - Tag with `bufferInfo.presentationTimeUs`
  - `keyframe = (bufferInfo.flags and MediaCodec.BUFFER_FLAG_KEY_FRAME) != 0`

### iOS (Swift)

- `AVCaptureSession` → `VTCompressionSession`:
  - `kVTCompressionPropertyKey_ProfileLevel = kVTProfileLevel_H264_Baseline_AutoLevel`
  - `kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration = 1` (seconds)
- In the output callback:
  - Convert AVCC length-prefixed NALs to bare NALs (strip the 4-byte length prefix).
  - On keyframes, extract SPS/PPS via
    `CMVideoFormatDescriptionGetH264ParameterSetAtIndex` and send them with
    the AU.
- Forward `{ sps, pps, nalus, ptsUs, keyframe }` via `FlutterEventChannel`.

### Dart-side wiring

```dart
final source = NativeCameraH264Source(
  onRequestKeyframe: () =>
      const MethodChannel('dart_rtsp/encoder').invokeMethod('idr'),
);

const EventChannel('dart_rtsp/h264').receiveBroadcastStream().listen((e) {
  final m = e as Map;
  source.push(
    sps:     m['sps']     as Uint8List?,
    pps:     m['pps']     as Uint8List?,
    nalus:   (m['nalus']  as List).cast<Uint8List>(),
    ptsUs:   m['ptsUs']   as int,
    keyframe: m['keyframe'] as bool,
  );
});

final server = RtspServer(source: source);
await server.start(); // resolves once SPS+PPS have arrived
```

## What is intentionally out of scope

- The Android/iOS platform plugins themselves. The repo stays Dart-only;
  the native bridge belongs in a Flutter plugin package.
- RTCP sender reports. The session ignores RTCP RR packets it receives.
  Adding SR/RR is straightforward but unnecessary for VLC / ffplay
  playback on a LAN.
- Audio. The current SDP advertises a single H.264 video track. Adding an
  AAC track means a second `H264Source`-like abstraction (`AacSource`) and
  a second `m=audio` line in SDP.
