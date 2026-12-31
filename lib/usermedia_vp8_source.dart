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
    this.threads = 1,
    this.logTimings = false,
    this.libraryPath,
    this.idleTimeout = const Duration(seconds: 5),
    Future<CameraCapture> Function(CaptureConfig)? startCapture,
  }) : _startCapture = startCapture;

  /// Requested capture size; encoded size is cropped to multiples of 16.
  final int width;
  final int height;
  final int fps;

  /// Target bitrate in bits/second.
  final int bitrate;
  final int keyframeInterval;

  /// `Vp8EncoderDart` speed (see [CaptureConfig.vp8Speed]): a 0–2 preset
  /// with the pinned media_codecs, libvpx `cpu_used` with the real-time port.
  final int speed;

  /// Cores for the pure-Dart VP8 encoder (see [CaptureConfig.vp8Threads]).
  final int threads;

  /// Prints average capture and encode times every 10 s.
  final bool logTimings;

  /// Explicit usermedia_ffi path; see [CaptureConfig.libraryPath].
  final String? libraryPath;

  /// How long the camera stays open after the last session ends (covers the
  /// gap between a client's DESCRIBE probe and its PLAY).
  final Duration idleTimeout;
  final Future<CameraCapture> Function(CaptureConfig)? _startCapture;

  int _refs = 0;
  Future<CameraCapture>? _starting;
  CameraCapture? _capture;
  StreamSubscription<CapturedFrame>? _captureErrors;
  Future<void>? _shuttingDown;
  Future<void>? _closeFuture;
  Completer<void>? _cancelStarting;
  Object? _shutdownError;
  StackTrace? _shutdownStack;
  bool _closed = false;
  Timer? _idle;

  /// Camera label once capture has started.
  String? get deviceLabel => _capture?.deviceLabel;

  /// [FrameSourceFactory] for [RtspServer].
  FrameSource newSource() => _Vp8Session(this);

  /// Stops capture, waiting for any in-flight startup. A closed camera cannot
  /// be reopened.
  Future<void> close() {
    if (_closeFuture != null) return _closeFuture!;
    if (_shutdownError != null) {
      return Future.error(_shutdownError!, _shutdownStack);
    }
    _closed = true;
    _idle?.cancel();
    final cancel = _cancelStarting;
    if (cancel != null && !cancel.isCompleted) cancel.complete();
    _refs = 0;
    return _closeFuture = _shutdown();
  }

  Future<CameraCapture> _acquire() async {
    if (_closed) throw StateError('Camera is closed');
    _refs++;
    _idle?.cancel();
    Future<CameraCapture>? starting;
    try {
      final shuttingDown = _shuttingDown;
      if (shuttingDown != null) await shuttingDown;
      if (_closed) throw StateError('Camera is closed');
      starting = _starting ??=
          _beginCapture(
            CaptureConfig(
              codec: CaptureCodec.vp8,
              width: width,
              height: height,
              fps: fps,
              bitrate: bitrate,
              keyframeInterval: keyframeInterval,
              vp8Speed: speed,
              vp8Threads: threads,
              logTimings: logTimings,
              libraryPath: libraryPath,
            ),
          ).then((c) {
            _capture = c;
            // A dead capture must not be reused by the next session.
            _captureErrors = c.frames.listen(
              null,
              onError: (Object _) {
                if (identical(_capture, c)) unawaited(_shutdown());
              },
            );
            return c;
          });
      final capture = await starting;
      if (_closed) throw StateError('Camera is closed');
      return capture;
    } catch (error, stack) {
      if (_refs > 0) _refs--;
      if (error is CaptureCleanupException) {
        _closed = true;
        _shutdownError = error;
        _shutdownStack = stack;
      }
      if (starting != null &&
          identical(_starting, starting) &&
          _shuttingDown == null) {
        _starting = null;
      }
      rethrow;
    }
  }

  Future<CameraCapture> _beginCapture(CaptureConfig config) {
    final startCapture = _startCapture;
    if (startCapture != null) return startCapture(config);
    final cancellation = Completer<void>();
    _cancelStarting = cancellation;
    return UserMediaCapture.start(config, cancellation: cancellation.future);
  }

  void _release() {
    if (_refs > 0) _refs--;
    if (_refs > 0 || _closed) return;
    _idle?.cancel();
    _idle = Timer(idleTimeout, () {
      if (_refs == 0 && !_closed) unawaited(_shutdown());
    });
  }

  Future<void> _shutdown() {
    if (_shuttingDown != null) return _shuttingDown!;
    final shutdown = _shutdownOnce();
    _shuttingDown = shutdown;
    shutdown.then<void>(
      (_) {
        if (identical(_shuttingDown, shutdown)) _shuttingDown = null;
      },
      onError: (Object error, StackTrace stack) {
        _closed = true;
        _shutdownError = error;
        _shutdownStack = stack;
        if (identical(_shuttingDown, shutdown)) _shuttingDown = null;
      },
    );
    return shutdown;
  }

  Future<void> _shutdownOnce() async {
    try {
      final starting = _starting;
      if (starting != null) await starting;
    } on CaptureStartCancelled {
      if (!_closed) rethrow;
    } finally {
      final capture = _capture;
      final errors = _captureErrors;
      _capture = null;
      _captureErrors = null;
      _starting = null;
      try {
        await errors?.cancel();
      } finally {
        await capture?.stop();
      }
    }
  }
}

class _Vp8Session implements FrameSource {
  _Vp8Session(this._camera);

  final UserMediaVp8Camera _camera;
  CameraCapture? _capture;
  Future<void>? _starting;
  Future<void>? _stopping;
  bool _stopped = false;

  @override
  String get sdpEncodingName => 'VP8';

  @override
  int get clockRate => 90000;

  @override
  String? get sdpFmtp => null;

  @override
  int get rtpTickPerFrame => 90000 ~/ _camera.fps;

  @override
  Future<void> start() {
    if (_stopped) return Future.error(StateError('Camera source is stopped'));
    return _starting ??= _startOnce();
  }

  Future<void> _startOnce() async {
    final capture = await _camera._acquire();
    if (_stopped) {
      _camera._release();
      throw StateError('Camera source stopped during startup');
    }
    _capture = capture;
  }

  @override
  Future<void> stop() => _stopping ??= _stopOnce();

  Future<void> _stopOnce() async {
    _stopped = true;
    try {
      await _starting;
    } catch (_) {
      // The caller of start() receives the startup error.
      return;
    }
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
