import 'dart:async';

import 'package:dart_rtsp/server/usermedia_capture.dart';
import 'package:dart_rtsp/usermedia_vp8_source.dart';
import 'package:test/test.dart';

class _Capture implements CameraCapture {
  _Capture({this.stopGate, this.stopError});

  final Future<void>? stopGate;
  final Object? stopError;
  final stopped = Completer<void>();
  final controller = StreamController<CapturedFrame>.broadcast();
  int stops = 0;

  @override
  String get deviceLabel => 'test camera';

  @override
  Stream<CapturedFrame> get frames => controller.stream;

  @override
  void requestKeyframe() {}

  @override
  Future<void> stop() async {
    stops++;
    if (!stopped.isCompleted) stopped.complete();
    await stopGate;
    await controller.close();
    if (stopError != null) throw stopError!;
  }
}

void main() {
  test(
    'closing during startup waits and releases the resulting capture',
    () async {
      final gate = Completer<CameraCapture>();
      final capture = _Capture();
      final camera = UserMediaVp8Camera(startCapture: (_) => gate.future);
      final source = camera.newSource();
      final start = expectLater(source.start(), throwsStateError);
      var closed = false;
      final close = camera.close().then((_) => closed = true);
      await Future<void>.delayed(Duration.zero);
      expect(closed, isFalse);
      await expectLater(camera.newSource().start(), throwsStateError);
      gate.complete(capture);
      await start;
      await close;
      await source.stop();
      expect(capture.stops, 1);
      await camera.close();
      expect(capture.stops, 1);
    },
  );

  test(
    'stopping a source during startup releases its eventual lease',
    () async {
      final gate = Completer<CameraCapture>();
      final capture = _Capture();
      final camera = UserMediaVp8Camera(
        startCapture: (_) => gate.future,
        idleTimeout: const Duration(days: 1),
      );
      final source = camera.newSource();
      final start = expectLater(source.start(), throwsStateError);
      final stop = source.stop();
      gate.complete(capture);
      await start;
      await stop;
      await camera.close();
      expect(capture.stops, 1);
      await expectLater(source.start(), throwsStateError);
    },
  );

  test('shared sessions open once and release after the last source', () async {
    final capture = _Capture();
    var starts = 0;
    final camera = UserMediaVp8Camera(
      startCapture: (_) async {
        starts++;
        return capture;
      },
      idleTimeout: const Duration(days: 1),
    );
    final first = camera.newSource();
    final second = camera.newSource();
    await Future.wait([first.start(), first.start(), second.start()]);
    expect(starts, 1);
    await first.stop();
    expect(capture.stops, 0);
    await second.stop();
    await camera.close();
    expect(capture.stops, 1);
  });

  test('a new capture waits for the previous capture to stop', () async {
    final stopGate = Completer<void>();
    final firstCapture = _Capture(stopGate: stopGate.future);
    final secondCapture = _Capture();
    var starts = 0;
    final camera = UserMediaVp8Camera(
      idleTimeout: Duration.zero,
      startCapture: (_) async => ++starts == 1 ? firstCapture : secondCapture,
    );
    final first = camera.newSource();
    await first.start();
    await first.stop();
    await firstCapture.stopped.future.timeout(const Duration(seconds: 2));
    final second = camera.newSource();
    final starting = second.start();
    await Future<void>.delayed(Duration.zero);
    expect(starts, 1);
    stopGate.complete();
    await starting.timeout(const Duration(seconds: 2));
    expect(starts, 2);
    await second.stop();
    await camera.close();
    expect(firstCapture.stops, 1);
    expect(secondCapture.stops, 1);
  });

  test('startup failure is reported and the next source can retry', () async {
    final capture = _Capture();
    var starts = 0;
    final camera = UserMediaVp8Camera(
      startCapture: (_) async {
        if (++starts == 1) throw StateError('camera unavailable');
        return capture;
      },
    );
    final first = camera.newSource();
    await expectLater(first.start(), throwsStateError);
    await first.stop();
    final second = camera.newSource();
    await second.start();
    await second.stop();
    await camera.close();
    expect(starts, 2);
    expect(capture.stops, 1);
  });

  test('a failed capture stop prevents reopening and remains visible', () async {
    final capture = _Capture(stopError: StateError('camera stop failed'));
    final camera = UserMediaVp8Camera(startCapture: (_) async => capture);
    final source = camera.newSource();
    await source.start();
    await source.stop();
    await expectLater(camera.close(), throwsStateError);
    await expectLater(camera.newSource().start(), throwsStateError);
    await expectLater(camera.close(), throwsStateError);
    expect(capture.stops, 1);
  });
}
