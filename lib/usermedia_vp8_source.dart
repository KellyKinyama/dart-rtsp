// Live VP8 from the local webcam for the VP8 RTSP server
// (lib/rtsp_server.dart): dart_usermedia capture + media_codecs' pure-Dart
// VP8 encoder. No libvpx needed; works wherever dart_usermedia can capture
// (Windows, Linux, Android).

import 'dart:async';

import 'rtsp_server.dart';
import 'server/usermedia_capture.dart';

/// Shared webcam + VP8 encoder. [RtspServer] builds a fresh [FrameSource]
/// per session (and one more per DESCRIBE), so the camera is opened once
/// here, reference-counted across sessions, and released [idleTimeout]
/// after the last session ends.
///
/// ```dart
/// final camera = UserMediaVp8Camera();
/// final server = RtspServer(frameSourceFactory: camera.newSource);
/// await server.bind(InternetAddress.anyIPv4, 8554); // rtsp://…/live.sdp
/// ```
class UserMediaVp8Camera {
  UserMediaVp8Camera({
    this.width = 640,
    this.height = 480,
    this.fps = 30,
    this.bitrate = 1000000,
    this.keyframeInterval = 60,
    this.speed = 2,
    this.libraryPath,
    this.idleTimeout = const Duration(seconds: 5),
  });

  /// Requested capture size; encoded size is cropped to multiples of 16.
  final int width;
  final int height;
  final int fps;

  /// Target bitrate in bits/second.
  final int bitrate;
  final int keyframeInterval;

  /// `Vp8EncoderDart` speed preset: 0 best compression … 2 fastest (live
  /// 640x480 needs 1–2; see media_codecs' Vp8EncoderDart docs).
  final int speed;

  /// Explicit usermedia_ffi path; see [CaptureConfig.libraryPath].
  final String? libraryPath;

  /// How long the camera stays open after the last session ends (covers the
  /// gap between a client's DESCRIBE probe and its PLAY).
  final Duration idleTimeout;

  int _refs = 0;
  Future<UserMediaCapture>? _starting;
  UserMediaCapture? _capture;
  Timer? _idle;

  /// Camera label once capture has started.
  String? get deviceLabel => _capture?.deviceLabel;

  /// [FrameSourceFactory] for [RtspServer].
  FrameSource newSource() => _Vp8Session(this);

  /// Stops capture immediately.
  Future<void> close() async {
    _idle?.cancel();
    _refs = 0;
    await _shutdown();
  }

  Future<UserMediaCapture> _acquire() async {
    _refs++;
    _idle?.cancel();
    final starting = _starting ??= UserMediaCapture.start(CaptureConfig(
      codec: CaptureCodec.vp8,
      width: width,
      height: height,
      fps: fps,
      bitrate: bitrate,
      keyframeInterval: keyframeInterval,
      vp8Speed: speed,
      libraryPath: libraryPath,
    )).then((c) {
      _capture = c;
      // A dead capture must not be reused by the next session.
      c.frames.listen(null, onError: (Object _) => _shutdown());
      return c;
    });
    try {
      return await starting;
    } catch (_) {
      _refs--;
      if (identical(_starting, starting)) _starting = null;
      rethrow;
    }
  }

  void _release() {
    if (_refs > 0) _refs--;
    if (_refs > 0) return;
    _idle?.cancel();
    _idle = Timer(idleTimeout, () {
      if (_refs == 0) _shutdown();
    });
  }

  Future<void> _shutdown() async {
    final c = _capture;
    _capture = null;
    _starting = null;
    await c?.stop();
  }
}

class _Vp8Session implements FrameSource {
  _Vp8Session(this._camera);

  final UserMediaVp8Camera _camera;
  UserMediaCapture? _capture;

  @override
  String get sdpEncodingName => 'VP8';

  @override
  int get clockRate => 90000;

  @override
  String? get sdpFmtp => null;

  @override
  int get rtpTickPerFrame => 90000 ~/ _camera.fps;

  @override
  Future<void> start() async {
    _capture ??= await _camera._acquire();
  }

  @override
  Future<void> stop() async {
    if (_capture == null) return;
    _capture = null;
    _camera._release();
  }

  /// Live frames, starting at the next keyframe (one is requested on
  /// subscribe) so the client's decoder never sees a delta frame first.
  @override
  Stream<EncodedFrame> frames() {
    final capture = _capture;
    if (capture == null) {
      return Stream.error(StateError('frames() called before start()'));
    }
    StreamSubscription<CapturedFrame>? sub;
    late final StreamController<EncodedFrame> out;
    out = StreamController<EncodedFrame>(
      onListen: () {
        var started = false;
        sub = capture.frames.listen(
          (f) {
            if (!started) {
              if (!f.keyframe) return;
              started = true;
            }
            // Capture micros -> 90 kHz RTP clock.
            out.add(EncodedFrame(f.data, (f.ptsUs * 9 ~/ 100) & 0xffffffff));
          },
          onError: out.addError,
          onDone: out.close,
        );
        capture.requestKeyframe();
      },
      onCancel: () => sub?.cancel(),
    );
    return out.stream;
  }
}
