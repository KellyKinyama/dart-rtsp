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
    this.vp8Threads = 1,
    this.logTimings = false,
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

  /// VP8 only: `Vp8EncoderDart` speed. With the pinned media_codecs this is
  /// a preset (0 best … 2 fastest); media_codecs builds with the libvpx
  /// real-time port take libvpx `cpu_used` instead (e.g. -6).
  final int vp8Speed;

  /// VP8 only: with 2 or more, encoding runs on a dedicated isolate that
  /// overlaps with camera reads and conversion, keeping only the newest frame
  /// when it falls behind; the value is also passed to `Vp8EncoderDart` as
  /// its worker-isolate count (used by encoders whose `encodeAsync` is
  /// parallel). 1 encodes on the capture isolate alone.
  final int vp8Threads;

  /// Prints average read, colour-conversion and encode times every 10 s.
  final bool logTimings;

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
    final lib =
        config.libraryPath ??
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
        worker.ready,
        cancellation,
      ).timeout(startupTimeout);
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
  final libDir = await Isolate.resolvePackageUri(
    Uri.parse('package:dart_usermedia/'),
  );
  if (libDir == null) return null;
  for (final sub in const ['', 'Release/', 'Debug/']) {
    final f = File.fromUri(
      libDir.resolve('../native/usermedia_ffi/build/$sub$name'),
    );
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

  Future<void> shutdown({bool confirm = true}) async {
    try {
      try {
        await encoder?.closeAsync();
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
        .getUserMedia(
          um.MediaStreamConstraints(
            video: (c) {
              c.video.width = um.IntIdeal(cfg.width);
              c.video.height = um.IntIdeal(cfg.height);
            },
          ),
        )
        .videoTracks
        .single;
    final reader = track.newReader();
    final clock = Stopwatch()..start();
    final timing = Stopwatch();
    var readUs = 0, encodeUs = 0, timedFrames = 0;
    var lastReport = 0;
    Future<void> loop() async {
      while (running) {
        try {
          timing
            ..reset()
            ..start();
          final (frame, release) = reader.read();
          readUs += timing.elapsedMicroseconds;
          try {
            if (encoder == null) {
              if (frame.format != um.FrameFormat.rgb32 &&
                  frame.format != um.FrameFormat.bgra) {
                throw StateError('unsupported camera format ${frame.format}');
              }
              final e = _Encoder.create(cfg, frame.width, frame.height, out);
              encoder = e;
              out.send(('ready', label, e.width, e.height));
            }
            final key = forceKey;
            forceKey = false;
            final started = timing.elapsedMicroseconds;
            final current = encoder!;
            if (current is _PipelinedVp8Encoder) {
              // The encoder isolate posts frames to `out` itself.
              current.submit(frame, clock.elapsedMicroseconds, forceKey: key);
              encodeUs += timing.elapsedMicroseconds - started;
              timedFrames++;
              // Reading blocks; yield so encoder replies can be handled.
              await Future<void>.delayed(Duration.zero);
            } else {
              final (data, isKey) = await current.encodeAsync(
                frame,
                forceKey: key,
              );
              encodeUs += timing.elapsedMicroseconds - started;
              timedFrames++;
              if (data.isNotEmpty) {
                out.send((
                  'frame',
                  TransferableTypedData.fromList([data]),
                  clock.elapsedMicroseconds,
                  isKey,
                ));
              }
            }
          } finally {
            release();
          }
          if (cfg.logTimings &&
              clock.elapsedMilliseconds - lastReport >= 10000 &&
              timedFrames > 0) {
            final seconds = (clock.elapsedMilliseconds - lastReport) / 1000;
            final current = encoder!;
            final pipeline = current is _PipelinedVp8Encoder
                ? ', ${current.takeStats(seconds)} (pipelined)'
                : '';
            print(
              'capture: ${(timedFrames / seconds).toStringAsFixed(1)} fps, '
              'read ${readUs ~/ timedFrames ~/ 1000} ms, '
              'convert ${current.convertUs ~/ timedFrames ~/ 1000} ms, '
              'convert+encode ${encodeUs ~/ timedFrames ~/ 1000} ms '
              '(${cfg.vp8Threads} thread(s))$pipeline',
            );
            lastReport = clock.elapsedMilliseconds;
            readUs = encodeUs = timedFrames = 0;
            current.convertUs = 0;
          }
        } catch (e) {
          if (e is um.MediaCleanupException) cleanupConfirmed = false;
          out.send(('fatal', '$e'));
          running = false;
        }
        // Yield so 'stop' / 'keyframe' messages are handled between frames.
        await Future<void>.delayed(Duration.zero);
      }
      await shutdown(confirm: cleanupConfirmed);
    }

    unawaited(loop());
  } catch (e) {
    out.send(('fatal', '$e'));
    unawaited(shutdown(confirm: e is! um.MediaCleanupException));
  }
}

/// Encoder abstraction used inside the capture isolate.
abstract class _Encoder {
  int get width;
  int get height;

  /// Microseconds spent converting camera frames, for [CaptureConfig.logTimings].
  int convertUs = 0;
  (Uint8List, bool) encode(um.VideoFrame frame, {required bool forceKey});

  /// As [encode]; may use worker isolates. The frame is consumed before the
  /// first suspension, so it can be released once the future completes.
  Future<(Uint8List, bool)> encodeAsync(
    um.VideoFrame frame, {
    required bool forceKey,
  }) async => encode(frame, forceKey: forceKey);
  void close();

  /// As [close], waiting for helper isolates to stop.
  Future<void> closeAsync() async => close();

  static _Encoder create(CaptureConfig cfg, int w, int h, SendPort out) =>
      switch (cfg.codec) {
        CaptureCodec.h264 => _H264Encoder(cfg, w, h),
        CaptureCodec.vp8 when cfg.vp8Threads >= 2 => _PipelinedVp8Encoder(
          cfg,
          w,
          h,
          out,
        ),
        CaptureCodec.vp8 => _Vp8Encoder(cfg, w, h),
      };
}

class _H264Encoder extends _Encoder {
  _H264Encoder(CaptureConfig cfg, this.width, this.height)
    : _enc = um.H264Encoder(
        width: width,
        height: height,
        fps: cfg.fps,
        bitrate: cfg.bitrate,
      );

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

class _Vp8Encoder extends _Encoder {
  _Vp8Encoder(CaptureConfig cfg, int w, int h)
    : width = w & ~15,
      height = h & ~15,
      _threads = cfg.vp8Threads,
      _enc = mc.Vp8EncoderDart(
        width: w & ~15,
        height: h & ~15,
        fps: cfg.fps,
        bitrate: cfg.bitrate,
        keyframeInterval: cfg.keyframeInterval,
        speed: cfg.vp8Speed,
        threads: cfg.vp8Threads,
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
  final int _threads;
  late final Uint8List _i420;

  @override
  (Uint8List, bool) encode(um.VideoFrame frame, {required bool forceKey}) {
    _convert(frame);
    final e = _enc.encode(_i420, forceKeyframe: forceKey);
    return (e.data, e.keyframe);
  }

  @override
  Future<(Uint8List, bool)> encodeAsync(
    um.VideoFrame frame, {
    required bool forceKey,
  }) async {
    if (_threads < 2) return encode(frame, forceKey: forceKey);
    _convert(frame);
    final e = await _enc.encodeAsync(_i420, forceKeyframe: forceKey);
    return (e.data, e.keyframe);
  }

  final _convertClock = Stopwatch();

  void _convert(um.VideoFrame frame) {
    _convertClock
      ..reset()
      ..start();
    _bgrxToI420(frame.data, frame.width, _i420, width, height);
    convertUs += _convertClock.elapsedMicroseconds;
  }

  @override
  void close() => _enc.close();
}

/// VP8 encoding on a dedicated isolate, so reading and converting the next
/// camera frame overlaps with encoding the current one. Every converted frame
/// is handed to the encoder isolate, which always encodes the newest frame it
/// has and drops older ones to bound latency. The capture isolate blocks in
/// the camera read, so the drop decision must live on the encoder side.
/// Encoded frames go straight from the encoder isolate to the consumer.
class _PipelinedVp8Encoder extends _Encoder {
  _PipelinedVp8Encoder(CaptureConfig cfg, int w, int h, SendPort out)
    : width = w & ~15,
      height = h & ~15 {
    if (width == 0 || height == 0) {
      throw StateError('capture ${w}x$h is smaller than 16x16');
    }
    _replies.listen(_onReply);
    _spawn = Isolate.spawn(
      _vp8EncoderMain,
      (_replies.sendPort, out, cfg, width, height),
      onError: out,
      errorsAreFatal: true,
    ).then((isolate) => _isolate = isolate);
  }

  @override
  final int width;
  @override
  final int height;
  final _replies = ReceivePort();
  late final Future<Isolate> _spawn;
  Isolate? _isolate;
  SendPort? _encoder;
  // Holds the newest frame until the encoder isolate is ready.
  (TransferableTypedData, int, bool)? _early;
  final _closed = Completer<void>();
  final _convertClock = Stopwatch();
  int _encoded = 0;
  int _encodeUs = 0;
  int _skipped = 0;

  /// Encoder-side rate, time per frame and drops since the last call.
  String takeStats(double seconds) {
    final perFrame = _encoded == 0 ? 0 : _encodeUs ~/ _encoded ~/ 1000;
    final stats =
        'encoded ${(_encoded / seconds).toStringAsFixed(1)} fps '
        '($perFrame ms each), skipped $_skipped';
    _encoded = _encodeUs = _skipped = 0;
    return stats;
  }

  void submit(um.VideoFrame frame, int ptsUs, {required bool forceKey}) {
    _convertClock
      ..reset()
      ..start();
    final i420 = Uint8List(mc.I420Frame.sizeFor(width, height));
    _bgrxToI420(frame.data, frame.width, i420, width, height);
    convertUs += _convertClock.elapsedMicroseconds;
    final message = (TransferableTypedData.fromList([i420]), ptsUs, forceKey);
    final encoder = _encoder;
    if (encoder != null) {
      encoder.send(message);
      return;
    }
    final early = _early;
    if (early == null) {
      _early = message;
    } else {
      _skipped++;
      _early = (message.$1, ptsUs, forceKey || early.$3);
    }
  }

  void _onReply(Object? message) {
    switch (message) {
      case SendPort port:
        _encoder = port;
        final early = _early;
        _early = null;
        if (early != null) port.send(early);
      case ('done', int us):
        _encoded++;
        _encodeUs += us;
      case 'skip':
        _skipped++;
      case 'closed':
        if (!_closed.isCompleted) _closed.complete();
    }
  }

  @override
  (Uint8List, bool) encode(um.VideoFrame frame, {required bool forceKey}) =>
      throw UnsupportedError('Use submit() for pipelined encoding');

  @override
  void close() => unawaited(closeAsync());

  @override
  Future<void> closeAsync() async {
    try {
      final isolate = await _spawn.timeout(const Duration(seconds: 5));
      final encoder = _encoder;
      if (encoder != null) {
        // Lets the encoder stop its worker isolates before it exits.
        encoder.send('close');
        await _closed.future.timeout(
          const Duration(seconds: 5),
          onTimeout: () {},
        );
      }
      isolate.kill(priority: Isolate.immediate);
    } on Object {
      _isolate?.kill(priority: Isolate.immediate);
    } finally {
      _replies.close();
    }
  }
}

void _vp8EncoderMain((SendPort, SendPort, CaptureConfig, int, int) args) {
  final (capture, out, cfg, width, height) = args;
  final port = ReceivePort();
  final encoder = mc.Vp8EncoderDart(
    width: width,
    height: height,
    fps: cfg.fps,
    bitrate: cfg.bitrate,
    keyframeInterval: cfg.keyframeInterval,
    speed: cfg.vp8Speed,
    threads: cfg.vp8Threads,
  );
  capture.send(port.sendPort);
  (TransferableTypedData, int, bool)? latest;
  var draining = false;
  var closing = false;

  void finish() {
    encoder.close();
    port.close();
    capture.send('closed');
  }

  Future<void> drain() async {
    draining = true;
    while (!closing) {
      // Frames that arrived during the last encode are queued as messages;
      // yield so they are received and only the newest one is encoded.
      await Future<void>.delayed(Duration.zero);
      final next = latest;
      if (next == null || closing) break;
      latest = null;
      final (data, ptsUs, forceKey) = next;
      final clock = Stopwatch()..start();
      try {
        final frame = await encoder.encodeAsync(
          data.materialize().asUint8List(),
          forceKeyframe: forceKey,
        );
        if (frame.data.isNotEmpty) {
          out.send((
            'frame',
            TransferableTypedData.fromList([frame.data]),
            ptsUs,
            frame.keyframe,
          ));
        }
      } catch (error) {
        out.send(('fatal', 'VP8 encoder: $error'));
      }
      capture.send(('done', clock.elapsedMicroseconds));
    }
    draining = false;
    if (closing) finish();
  }

  port.listen((message) {
    switch (message) {
      case (TransferableTypedData data, int ptsUs, bool forceKey):
        final previous = latest;
        if (previous != null) {
          capture.send('skip');
          // A dropped frame's keyframe request carries over.
          forceKey = forceKey || previous.$3;
        }
        latest = (data, ptsUs, forceKey);
        if (!draining && !closing) unawaited(drain());
      case 'close':
        closing = true;
        if (!draining) finish();
    }
  });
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
