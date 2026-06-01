import 'dart:async';
import 'dart:typed_data';

/// One displayable picture: ordered NAL units (no Annex-B start codes).
/// SPS/PPS may be included inline when the source wants to refresh them
/// at IDR boundaries; the server will still advertise them in SDP.
class AccessUnit {
  final List<Uint8List> nalus;

  /// Capture / presentation timestamp. The server converts this to a
  /// 90 kHz RTP timestamp using a session-local epoch.
  final Duration pts;

  /// True when this AU is an IDR (or starts with one). Used so late-joining
  /// clients can be primed with the most recent keyframe.
  final bool keyframe;

  AccessUnit({required this.nalus, required this.pts, this.keyframe = false});
}

/// Live or pre-recorded source of H.264 access units.
///
/// Contract:
/// - [start] must complete only after [sps] and [pps] are available.
/// - [accessUnits] is a broadcast stream; every active RTSP session
///   subscribes independently.
/// - [latestKeyframe], when non-null, is delivered immediately to each
///   new subscriber so playback can begin without waiting a full GOP.
abstract class H264Source {
  Uint8List get sps;
  Uint8List get pps;

  Stream<AccessUnit> get accessUnits;

  AccessUnit? get latestKeyframe;

  /// Hint to the encoder to emit an IDR as soon as possible. No-op for
  /// file-backed sources.
  void requestKeyframe() {}

  Future<void> start();
  Future<void> stop();
}
