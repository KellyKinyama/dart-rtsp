// Webcam capture + encode in a background isolate, shared by
// [UserMediaH264Source] and [UserMediaVp8Camera].
//
// dart_usermedia reads (and the encoders) are blocking, CPU-heavy calls, so
// they run off the RTSP server's isolate. The isolate posts each encoded
// frame back as TransferableTypedData (zero-copy):
//
//   webcam ─ dart_usermedia (RGB32) ─┬─ H.264: dart_usermedia H264Encoder
//                                    │         (Media Foundation; Windows)
//                                    └─ VP8:   BGRX→I420 + media_codecs
//                                              Vp8EncoderDart (pure Dart)

import 'dart:async';
import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:dart_usermedia/dart_usermedia.dart' as um;
import 'package:media_codecs/media_codecs.dart' as mc;

/// Codec produced by a [UserMediaCapture].
enum CaptureCodec { h264, vp8 }

/// Parameters for [UserMediaCapture.start].
class CaptureConfig {
  const CaptureConfig({
    required this.codec,
    this.width = 1280,
    this.height = 720,
    this.fps = 30,
    this.bitrate = 2000000,
    this.keyframeInterval = 60,
    this.vp8Speed = 2,
    this.libraryPath,
  });

  final CaptureCodec codec;

  /// Requested capture size; must be a native camera mode (else the camera
  /// default is used). VP8 output is cropped to multiples of 16.
  final int width;
  final int height;
  final int fps;

  /// Target bitrate in bits/second.
  final int bitrate;

  /// VP8 only: frames between keyframes. (The Media Foundation H.264
  /// encoder picks its own GOP, ~2 s.)
  final int keyframeInterval;

  /// VP8 only: `Vp8EncoderDart` speed preset (0 best … 2 fastest).
  final int vp8Speed;

  /// Explicit path to the usermedia_ffi shared library. When null it is
  /// located via [findUserMediaLibrary].
  final String? libraryPath;
}

/// One encoded frame from the capture isolate.
class CapturedFrame {
  CapturedFrame(this.data, this.ptsUs, this.keyframe);

  /// H.264: Annex-B bytes for one access unit. VP8: one compressed frame.
  final Uint8List data;

  /// Capture time in microseconds (monotonic, from capture start).
  final int ptsUs;

  /// VP8: frame is a keyframe. H.264: always false — scan NAL types.
  final bool keyframe;
}

/// The capture operations needed by a shared camera source.
abstract interface class CameraCapture {
  Stream<CapturedFrame> get frames;
  String get deviceLabel;
  void requestKeyframe();
  Future<void> stop();
}

/// Capture cleanup could not be confirmed; callers must not reuse the camera.
class CaptureCleanupException extends StateError {
  CaptureCleanupException(super.message);
}

/// Capture was stopped before the worker became ready.
class CaptureStartCancelled extends StateError {
  CaptureStartCancelled() : super('Capture startup cancelled');
}

/// A running capture isolate. Encoded frames arrive on [frames].
class UserMediaCapture implements CameraCapture {
  UserMediaCapture._(this._worker, this.deviceLabel, this.width, this.height);

  final _CaptureWorker _worker;

  /// Broadcast stream of encoded frames; errors if capture fails.
  @override
  Stream<CapturedFrame> get frames => _worker.frames;

  /// Camera label and the actual encoded size.
  @override
  final String deviceLabel;
  final int width;
  final int height;

  /// Spawns the isolate and waits until the camera and encoder are open.
  static Future<UserMediaCapture> start(
    CaptureConfig config, {
    Future<void>? cancellation,
  }) async {
    final lib = config.libraryPath ??
        await _withCancellation(findUserMediaLibrary(), cancellation);
    return _start(
      config,
      lib,
      _captureMain,
      const Duration(seconds: 20),
      const Duration(seconds: 5),
      cancellation,
    );
  }

  /// Exercises the isolate protocol without opening a native device.
  static Future<UserMediaCapture> startForTesting(
    CaptureConfig config,
    void Function((SendPort, CaptureConfig, String?)) entrypoint, {
    Duration startupTimeout = const Duration(seconds: 2),
    Duration shutdownTimeout = const Duration(seconds: 2),
    Future<void>? cancellation,
  }) => _start(
        config,
        config.libraryPath,
        entrypoint,
        startupTimeout,
        shutdownTimeout,
        cancellation,
      );

  static Future<UserMediaCapture> _start(
    CaptureConfig config,
    String? lib,
    void Function((SendPort, CaptureConfig, String?)) entrypoint,
    Duration startupTimeout,
    Duration shutdownTimeout,
    Future<void>? cancellation,
  ) async {
    final worker = _CaptureWorker(shutdownTimeout);
    try {
      await worker.spawn(entrypoint, config, lib);
      final (label, width, height) = await _withCancellation(
        worker.ready.timeout(startupTimeout),
        cancellation,
      );
      return UserMediaCapture._(worker, label, width, height);
    } catch (error, stack) {
      try {
        await worker.stop();
      } catch (cleanupError, cleanupStack) {
        Error.throwWithStackTrace(
          CaptureCleanupException(
            'Capture startup failed: $error; cleanup failed: $cleanupError',
          ),
          cleanupStack,
        );
      }
      Error.throwWithStackTrace(error, stack);
    }
  }

  static Future<T> _withCancellation<T>(
    Future<T> operation,
    Future<void>? cancellation,
  ) {
    if (cancellation == null) return operation;
    return Future.any([
      operation,
      cancellation.then<T>((_) => throw CaptureStartCancelled()),
    ]);
  }

  /// Asks the encoder for a keyframe as soon as possible (VP8 only).
  @override
  void requestKeyframe() => _worker.requestKeyframe();

  /// Stops only after the capture isolate confirms its cleanup completed.
  @override
  Future<void> stop() => _worker.stop();
}

class _CaptureWorker {
  _CaptureWorker(this._shutdownTimeout) {
    // Startup can fail before the isolate spawn future completes.
    _ready.future.then<void>((_) {}, onError: (Object _, StackTrace __) {});
    _recv.listen((m) {
      switch (m) {
        case SendPort p:
          _control = p;
          if (_stopRequested) p.send('stop');
        case ('ready', String label, int w, int h):
          if (!_ready.isCompleted) {
            if (_control == null) {
              _ready.completeError(StateError('Capture control port missing'));
            } else {
              _ready.complete((label, w, h));
            }
          }
        case ('frame', TransferableTypedData d, int pts, bool key):
          if (!_frames.isClosed) {
            _frames.add(CapturedFrame(d.materialize().asUint8List(), pts, key));
          }
        case ('fatal', String msg):
          _reportError(StateError('webcam capture: $msg'));
        case [Object? error, Object? _]:
          _reportError(StateError('webcam capture crashed: $error'));
        case 'stopped':
          if (!_cleanup.isCompleted) _cleanup.complete(null);
        case null:
          if (!_cleanup.isCompleted) {
            const message =
                'Capture isolate exited without cleanup confirmation';
            _cleanup.complete(message);
            _reportError(CaptureCleanupException(message));
          } else if (!_stopRequested) {
            _reportError(StateError('Capture isolate stopped unexpectedly'));
          }
      }
    });
  }

  final Duration _shutdownTimeout;
  final _recv = ReceivePort();
  final _frames = StreamController<CapturedFrame>.broadcast();
  final _ready = Completer<(String, int, int)>();
  final _cleanup = Completer<String?>();
  Isolate? _isolate;
  SendPort? _control;
  Future<void>? _stopping;
  bool _stopRequested = false;
  bool _reportedError = false;

  Stream<CapturedFrame> get frames => _frames.stream;
  Future<(String, int, int)> get ready => _ready.future;

  Future<void> spawn(
    void Function((SendPort, CaptureConfig, String?)) entrypoint,
    CaptureConfig config,
    String? lib,
  ) async {
    _isolate = await Isolate.spawn(
      entrypoint,
      (_recv.sendPort, config, lib),
      onError: _recv.sendPort,
      onExit: _recv.sendPort,
      errorsAreFatal: true,
    );
  }

  void _reportError(Object error) {
    if (_reportedError) return;
    _reportedError = true;
    if (!_ready.isCompleted) {
      _ready.completeError(error);
    } else if (!_stopRequested && !_frames.isClosed) {
      _frames.addError(error);
    }
  }

  void requestKeyframe() => _control?.send('keyframe');

  Future<void> stop() => _stopping ??= _stopOnce();

  Future<void> _stopOnce() async {
    _stopRequested = true;
    final isolate = _isolate;
    try {
      if (isolate == null) return;
      _control?.send('stop');
      final failure = await _cleanup.future.timeout(
        _shutdownTimeout,
        onTimeout: () => 'Capture cleanup timed out',
      );
      if (failure != null) throw CaptureCleanupException(failure);
    } finally {
      isolate?.kill(priority: Isolate.immediate);
      _recv.close();
      unawaited(_frames.close());
    }
  }
}

/// Locates usermedia_ffi in the dart_usermedia package's CMake build dir.
///
/// dart_usermedia's own loader only searches the *current* package root, so
/// dependants (like this one) must point it at the library. Returns null
/// when `USERMEDIA_FFI_PATH` is set (the loader honours it) or nothing is
/// found (the loader then tries the OS search path).
Future<String?> findUserMediaLibrary() async {
  if (Platform.environment['USERMEDIA_FFI_PATH']?.isNotEmpty ?? false) {
    return null;
  }
  final name = Platform.isWindows
      ? 'usermedia_ffi.dll'
      : Platform.isMacOS
          ? 'libusermedia_ffi.dylib'
          : 'libusermedia_ffi.so';
  final libDir =
      await Isolate.resolvePackageUri(Uri.parse('package:dart_usermedia/'));
  if (libDir == null) return null;
  for (final sub in const ['', 'Release/', 'Debug/']) {
    final f = File.fromUri(
        libDir.resolve('../native/usermedia_ffi/build/$sub$name'));
    if (f.existsSync()) return f.path;
  }
  return null;
}

// ---------------------------------------------------------------------------
// Capture isolate
// ---------------------------------------------------------------------------

void _captureMain((SendPort, CaptureConfig, String?) args) {
  final (out, cfg, libPath) = args;
  final control = ReceivePort();
  out.send(control.sendPort);

  var running = true;
  var forceKey = false;
  var cleanupConfirmed = true;
  control.listen((m) {
    if (m == 'stop') running = false;
    if (m == 'keyframe') forceKey = true;
  });

  um.VideoTrack? track;
  _Encoder? encoder;

  void shutdown({bool confirm = true}) {
    try {
      try {
        encoder?.close();
      } finally {
        track?.close();
      }
      if (confirm) out.send('stopped');
    } finally {
      control.close();
    }
  }

  try {
    // Loading by full path first makes dart_usermedia's later lookup by bare
    // file name resolve to the already-loaded module.
    if (libPath != null) DynamicLibrary.open(libPath);
    if (um.registerCameras().isEmpty) throw StateError('no camera found');
    final label = um
        .enumerateDevices()
        .where((d) => d.kind == um.MediaDeviceType.videoInput)
        .map((d) => d.label)
        .firstWhere((_) => true, orElse: () => 'camera');
    track = um
        .getUserMedia(um.MediaStreamConstraints(video: (c) {
          c.video.width = um.IntIdeal(cfg.width);
          c.video.height = um.IntIdeal(cfg.height);
        }))
        .videoTracks
        .single;
    final reader = track.newReader();
    final clock = Stopwatch()..start();
    void loop() {
      if (!running) {
        shutdown(confirm: cleanupConfirmed);
        return;
      }
      try {
        final (frame, release) = reader.read();
        try {
          if (encoder == null) {
            if (frame.format != um.FrameFormat.rgb32 &&
                frame.format != um.FrameFormat.bgra) {
              throw StateError('unsupported camera format ${frame.format}');
            }
            final e = _Encoder.create(cfg, frame.width, frame.height);
            encoder = e;
            out.send(('ready', label, e.width, e.height));
          }
          final key = forceKey;
          forceKey = false;
          final (data, isKey) = encoder!.encode(frame, forceKey: key);
          if (data.isNotEmpty) {
            out.send((
              'frame',
              TransferableTypedData.fromList([data]),
              clock.elapsedMicroseconds,
              isKey,
            ));
          }
        } finally {
          release();
        }
      } catch (e) {
        if (e is um.MediaCleanupException) cleanupConfirmed = false;
        out.send(('fatal', '$e'));
        running = false;
      }
      // Yield so 'stop' / 'keyframe' messages are handled between frames.
      Future(loop);
    }

    loop();
  } catch (e) {
    out.send(('fatal', '$e'));
    shutdown(confirm: e is! um.MediaCleanupException);
  }
}

/// Encoder abstraction used inside the capture isolate.
abstract class _Encoder {
  int get width;
  int get height;
  (Uint8List, bool) encode(um.VideoFrame frame, {required bool forceKey});
  void close();

  static _Encoder create(CaptureConfig cfg, int w, int h) =>
      switch (cfg.codec) {
        CaptureCodec.h264 => _H264Encoder(cfg, w, h),
        CaptureCodec.vp8 => _Vp8Encoder(cfg, w, h),
      };
}

class _H264Encoder implements _Encoder {
  _H264Encoder(CaptureConfig cfg, this.width, this.height)
      : _enc = um.H264Encoder(
            width: width, height: height, fps: cfg.fps, bitrate: cfg.bitrate);

  @override
  final int width;
  @override
  final int height;
  final um.H264Encoder _enc;

  @override
  (Uint8List, bool) encode(um.VideoFrame frame, {required bool forceKey}) =>
      (_enc.encode(frame), false);

  @override
  void close() => _enc.close();
}

class _Vp8Encoder implements _Encoder {
  _Vp8Encoder(CaptureConfig cfg, int w, int h)
      : width = w & ~15,
        height = h & ~15,
        _enc = mc.Vp8EncoderDart(
          width: w & ~15,
          height: h & ~15,
          fps: cfg.fps,
          bitrate: cfg.bitrate,
          keyframeInterval: cfg.keyframeInterval,
          speed: cfg.vp8Speed,
        ) {
    if (width == 0 || height == 0) {
      throw StateError('capture ${w}x$h is smaller than 16x16');
    }
    _i420 = Uint8List(mc.I420Frame.sizeFor(width, height));
  }

  @override
  final int width;
  @override
  final int height;
  final mc.Vp8EncoderDart _enc;
  late final Uint8List _i420;

  @override
  (Uint8List, bool) encode(um.VideoFrame frame, {required bool forceKey}) {
    _bgrxToI420(frame.data, frame.width, _i420, width, height);
    final e = _enc.encode(_i420, forceKeyframe: forceKey);
    return (e.data, e.keyframe);
  }

  @override
  void close() => _enc.close();
}

/// BGRX (RGB32) → packed I420 (BT.601 limited range), cropping the source
/// (stride [srcW]) to [w]x[h] (both even).
void _bgrxToI420(Uint8List src, int srcW, Uint8List dst, int w, int h) {
  final stride = srcW * 4;
  final cw = w >> 1;
  final uOff = w * h;
  final vOff = uOff + cw * (h >> 1);
  for (var y = 0; y < h; y += 2) {
    for (var x = 0; x < w; x += 2) {
      final i00 = y * stride + x * 4;
      final i01 = i00 + 4;
      final i10 = i00 + stride;
      final i11 = i10 + 4;
      final b0 = src[i00], g0 = src[i00 + 1], r0 = src[i00 + 2];
      final b1 = src[i01], g1 = src[i01 + 1], r1 = src[i01 + 2];
      final b2 = src[i10], g2 = src[i10 + 1], r2 = src[i10 + 2];
      final b3 = src[i11], g3 = src[i11 + 1], r3 = src[i11 + 2];
      dst[y * w + x] = _y(r0, g0, b0);
      dst[y * w + x + 1] = _y(r1, g1, b1);
      dst[(y + 1) * w + x] = _y(r2, g2, b2);
      dst[(y + 1) * w + x + 1] = _y(r3, g3, b3);
      final r = (r0 + r1 + r2 + r3) >> 2;
      final g = (g0 + g1 + g2 + g3) >> 2;
      final b = (b0 + b1 + b2 + b3) >> 2;
      final ci = (y >> 1) * cw + (x >> 1);
      dst[uOff + ci] = ((-38 * r - 74 * g + 112 * b + 128) >> 8) + 128;
      dst[vOff + ci] = ((112 * r - 94 * g - 18 * b + 128) >> 8) + 128;
    }
  }
}

int _y(int r, int g, int b) => ((66 * r + 129 * g + 25 * b + 128) >> 8) + 16;
