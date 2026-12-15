import 'dart:async';
import 'dart:typed_data';

import 'h264_source.dart';
import 'usermedia_capture.dart';

/// Live H.264 from the local webcam: dart_usermedia capture + the Media
/// Foundation H.264 encoder (Baseline profile). **Windows only** — that's
/// where dart_usermedia has an H.264 encoder.
///
/// ```dart
/// final server = RtspServer(source: UserMediaH264Source());
/// await server.start(); // rtsp://<host>:8554/<any-path>
/// ```
///
/// Capture runs once for the server's lifetime and is shared by every RTSP
/// session. The encoder emits an IDR about every 2 s; new sessions are
/// primed with the cached [latestKeyframe] (SPS/PPS prepended) so they can
/// start decoding immediately.
class UserMediaH264Source implements H264Source {
  UserMediaH264Source({
    this.width = 1280,
    this.height = 720,
    this.fps = 30,
    this.bitrate = 2000000,
    this.libraryPath,
  });

  final int width;
  final int height;
  final int fps;
  final int bitrate;

  /// Explicit usermedia_ffi path; see [CaptureConfig.libraryPath].
  final String? libraryPath;

  final _ctrl = StreamController<AccessUnit>.broadcast();
  final _ready = Completer<void>();
  UserMediaCapture? _capture;
  StreamSubscription<CapturedFrame>? _sub;
  Uint8List? _sps;
  Uint8List? _pps;
  AccessUnit? _latestKey;

  /// Camera label once [start] has completed.
  String? get deviceLabel => _capture?.deviceLabel;

  /// Encoded frame size once [start] has completed.
  int? get encodedWidth => _capture?.width;
  int? get encodedHeight => _capture?.height;

  @override
  Uint8List get sps => _sps ?? (throw StateError('SPS not available yet'));

  @override
  Uint8List get pps => _pps ?? (throw StateError('PPS not available yet'));

  @override
  Stream<AccessUnit> get accessUnits => _ctrl.stream;

  @override
  AccessUnit? get latestKeyframe => _latestKey;

  /// The Media Foundation encoder has no force-IDR control here; late
  /// joiners rely on [latestKeyframe] and the ~2 s GOP instead.
  @override
  void requestKeyframe() {}

  /// Opens the camera and waits until the encoder has produced SPS/PPS.
  @override
  Future<void> start() async {
    final capture = await UserMediaCapture.start(CaptureConfig(
      codec: CaptureCodec.h264,
      width: width,
      height: height,
      fps: fps,
      bitrate: bitrate,
      libraryPath: libraryPath,
    ));
    _capture = capture;
    _sub = capture.frames.listen(_onFrame, onError: (Object e) {
      if (!_ready.isCompleted) _ready.completeError(e);
      if (!_ctrl.isClosed) _ctrl.addError(e);
    });
    try {
      await _ready.future.timeout(const Duration(seconds: 10));
    } catch (_) {
      await stop();
      rethrow;
    }
  }

  @override
  Future<void> stop() async {
    await _sub?.cancel();
    _sub = null;
    await _capture?.stop();
    _capture = null;
    if (!_ctrl.isClosed) await _ctrl.close();
  }

  void _onFrame(CapturedFrame f) {
    final nalus = <Uint8List>[];
    Uint8List? sps;
    Uint8List? pps;
    var keyframe = false;
    for (final n in splitAnnexB(f.data)) {
      switch (n[0] & 0x1f) {
        case 7:
          sps = n;
        case 8:
          pps = n;
        case 5:
          keyframe = true;
        case 9: // access unit delimiter — not needed over RTP
          continue;
      }
      nalus.add(n);
    }
    if (sps != null) _sps = sps;
    if (pps != null) _pps = pps;
    if (!_ready.isCompleted && _sps != null && _pps != null) {
      _ready.complete();
    }
    if (nalus.isEmpty) return;

    // Make every IDR self-contained so late joiners primed with it can
    // decode even if the client ignores sprop-parameter-sets.
    if (keyframe && sps == null && _sps != null && _pps != null) {
      nalus.insertAll(0, [_sps!, _pps!]);
    }
    final au = AccessUnit(
      nalus: nalus,
      pts: Duration(microseconds: f.ptsUs),
      keyframe: keyframe,
    );
    if (keyframe) _latestKey = au;
    if (!_ctrl.isClosed) _ctrl.add(au);
  }
}

/// Splits an Annex-B byte stream on 3- or 4-byte start codes.
List<Uint8List> splitAnnexB(Uint8List b) {
  final starts = <int>[]; // index of the first NAL byte after a start code
  for (var i = 0; i + 2 < b.length; i++) {
    if (b[i] == 0 && b[i + 1] == 0 && b[i + 2] == 1) {
      starts.add(i + 3);
      i += 2;
    }
  }
  final out = <Uint8List>[];
  for (var k = 0; k < starts.length; k++) {
    var end = k + 1 < starts.length ? starts[k + 1] - 3 : b.length;
    // Trailing zeros belong to the next 4-byte start code.
    while (end > starts[k] && b[end - 1] == 0) {
      end--;
    }
    if (end > starts[k]) out.add(Uint8List.sublistView(b, starts[k], end));
  }
  return out;
}
