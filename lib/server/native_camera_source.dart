import 'dart:async';
import 'dart:typed_data';

import 'h264_source.dart';

/// Dart-side facade over a platform-provided H.264 encoder
/// (Android `MediaCodec`, iOS `VideoToolbox`).
///
/// The platform side is expected to push events shaped like:
/// ```
/// {
///   'sps':      Uint8List?,      // present on first event and on resolution change
///   'pps':      Uint8List?,
///   'nalus':    List<Uint8List>, // bare NALs (no Annex-B start codes), AU order
///   'ptsUs':    int,             // microseconds, monotonic
///   'keyframe': bool,
/// }
/// ```
/// Wire those events into [push]; [requestKeyframe] is delivered to the
/// platform side via the [onRequestKeyframe] callback (e.g. a MethodChannel
/// invocation).
///
/// This class is intentionally I/O-free so it can be used from `dart:io`,
/// Flutter, or tests with a fake feed.
class NativeCameraH264Source implements H264Source {
  final void Function()? onRequestKeyframe;

  NativeCameraH264Source({this.onRequestKeyframe});

  final Completer<void> _ready = Completer<void>();
  final StreamController<AccessUnit> _ctrl =
      StreamController<AccessUnit>.broadcast();

  Uint8List? _sps;
  Uint8List? _pps;
  AccessUnit? _latestKey;
  bool _started = false;

  @override
  Uint8List get sps {
    final s = _sps;
    if (s == null) throw StateError('SPS not yet received from encoder');
    return s;
  }

  @override
  Uint8List get pps {
    final p = _pps;
    if (p == null) throw StateError('PPS not yet received from encoder');
    return p;
  }

  @override
  Stream<AccessUnit> get accessUnits => _ctrl.stream;

  @override
  AccessUnit? get latestKeyframe => _latestKey;

  @override
  void requestKeyframe() => onRequestKeyframe?.call();

  @override
  Future<void> start() async {
    _started = true;
    // Wait until the platform delivers the first parameter sets so SDP
    // can be built with accurate sprop-parameter-sets.
    await _ready.future;
  }

  @override
  Future<void> stop() async {
    _started = false;
    await _ctrl.close();
  }

  /// Feed one encoder output into the source. Safe to call before [start];
  /// the first event carrying SPS+PPS unblocks `start()`.
  void push({
    Uint8List? sps,
    Uint8List? pps,
    required List<Uint8List> nalus,
    required int ptsUs,
    required bool keyframe,
  }) {
    if (sps != null) _sps = sps;
    if (pps != null) _pps = pps;

    if (!_ready.isCompleted && _sps != null && _pps != null) {
      _ready.complete();
    }

    if (!_started || _ctrl.isClosed) return;
    if (nalus.isEmpty) return;

    final au = AccessUnit(
      nalus: nalus,
      pts: Duration(microseconds: ptsUs),
      keyframe: keyframe,
    );
    if (keyframe) _latestKey = au;
    _ctrl.add(au);
  }
}
