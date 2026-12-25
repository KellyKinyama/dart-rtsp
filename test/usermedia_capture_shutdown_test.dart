import 'dart:async';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:dart_rtsp/server/usermedia_capture.dart';
import 'package:dart_rtsp/usermedia_vp8_source.dart';
import 'package:test/test.dart';

const _config = CaptureConfig(codec: CaptureCodec.vp8);

void _delayedCleanup((SendPort, CaptureConfig, String?) args) {
  final out = args.$1;
  final control = ReceivePort();
  var stopping = false;
  out.send(control.sendPort);
  out.send(('ready', 'fake camera', 320, 240));
  control.listen((message) {
    if (message == 'stop') {
      stopping = true;
      out.send((
        'frame',
        TransferableTypedData.fromList([Uint8List(1)]),
        0,
        true,
      ));
    } else if (message == 'keyframe' && stopping) {
      out.send('stopped');
      control.close();
    }
  });
}

void _unresponsiveAfterReady((SendPort, CaptureConfig, String?) args) {
  final out = args.$1;
  final control = ReceivePort();
  out.send(control.sendPort);
  out.send(('ready', 'fake camera', 320, 240));
  control.listen((_) {});
}

void _exitWithoutCleanup((SendPort, CaptureConfig, String?) args) {
  final out = args.$1;
  final control = ReceivePort();
  out.send(control.sendPort);
  out.send(('ready', 'fake camera', 320, 240));
  control.listen((message) {
    if (message == 'stop') control.close();
  });
}

void _slowStartup((SendPort, CaptureConfig, String?) args) {
  final out = args.$1;
  final control = ReceivePort();
  out.send(control.sendPort);
  control.listen((message) {
    if (message == 'stop') {
      out.send('stopped');
      control.close();
    }
  });
}

void _unresponsiveStartup((SendPort, CaptureConfig, String?) args) {
  final control = ReceivePort();
  args.$1.send(control.sendPort);
  control.listen((_) {});
}

void _startupFailure((SendPort, CaptureConfig, String?) args) {
  final out = args.$1;
  final control = ReceivePort();
  out.send(control.sendPort);
  out.send(('fatal', 'camera unavailable'));
  out.send('stopped');
  control.close();
}

void _unexpectedExit((SendPort, CaptureConfig, String?) args) {
  final out = args.$1;
  final control = ReceivePort();
  out.send(control.sendPort);
  out.send(('ready', 'fake camera', 320, 240));
  control.listen((message) {
    if (message == 'keyframe') {
      out.send('stopped');
      control.close();
    }
  });
}

void main() {
  test('stop waits for the worker cleanup acknowledgement', () async {
    final capture = await UserMediaCapture.startForTesting(
      _config,
      _delayedCleanup,
    );
    final stopReceived = capture.frames.first;
    var stopped = false;
    final stop = capture.stop().then((_) => stopped = true);
    await stopReceived.timeout(const Duration(seconds: 2));
    expect(stopped, isFalse);
    capture.requestKeyframe();
    await stop;
    expect(stopped, isTrue);
    await capture.stop();
  });

  test('unresponsive cleanup fails within the deadline', () async {
    final capture = await UserMediaCapture.startForTesting(
      _config,
      _unresponsiveAfterReady,
      shutdownTimeout: const Duration(milliseconds: 100),
    );
    await expectLater(
      capture.stop().timeout(const Duration(seconds: 2)),
      throwsA(isA<CaptureCleanupException>()),
    );
    await expectLater(capture.stop(), throwsA(isA<CaptureCleanupException>()));
  });

  test('worker exit without cleanup acknowledgement is an error', () async {
    final capture = await UserMediaCapture.startForTesting(
      _config,
      _exitWithoutCleanup,
    );
    await expectLater(capture.stop(), throwsA(isA<CaptureCleanupException>()));
  });

  test(
    'startup timeout asks the worker to stop and reports the timeout',
    () async {
      await expectLater(
        UserMediaCapture.startForTesting(
          _config,
          _slowStartup,
          startupTimeout: const Duration(milliseconds: 100),
        ),
        throwsA(isA<TimeoutException>()),
      );
    },
  );

  test('startup cancellation requests cleanup before the startup deadline',
      () async {
    final cancellation = Completer<void>();
    final start = UserMediaCapture.startForTesting(
      _config,
      _slowStartup,
      startupTimeout: const Duration(seconds: 20),
      shutdownTimeout: const Duration(seconds: 1),
      cancellation: cancellation.future,
    );
    cancellation.complete();
    await expectLater(
      start.timeout(const Duration(seconds: 3)),
      throwsA(isA<CaptureStartCancelled>()),
    );
  });

  test('cancelled startup reports unconfirmed cleanup', () async {
    final cancellation = Completer<void>();
    final start = UserMediaCapture.startForTesting(
      _config,
      _unresponsiveStartup,
      startupTimeout: const Duration(seconds: 20),
      shutdownTimeout: const Duration(milliseconds: 100),
      cancellation: cancellation.future,
    );
    cancellation.complete();
    await expectLater(
      start.timeout(const Duration(seconds: 3)),
      throwsA(isA<CaptureCleanupException>()),
    );
  });

  test('failed startup cleanup prevents later camera reuse', () async {
    final camera = UserMediaVp8Camera(
      startCapture: (config) => UserMediaCapture.startForTesting(
        config,
        _unresponsiveStartup,
        startupTimeout: const Duration(milliseconds: 100),
        shutdownTimeout: const Duration(milliseconds: 100),
      ),
    );
    await expectLater(
      camera.newSource().start(),
      throwsA(isA<CaptureCleanupException>()),
    );
    await expectLater(camera.newSource().start(), throwsStateError);
    await expectLater(camera.close(), throwsA(isA<CaptureCleanupException>()));
  });

  test('startup failure is preserved when worker cleanup succeeds', () async {
    await expectLater(
      UserMediaCapture.startForTesting(_config, _startupFailure),
      throwsA(
        isA<StateError>().having(
          (error) => error.message,
          'message',
          contains('camera unavailable'),
        ),
      ),
    );
  });

  test('unexpected worker exit reports an error to frame listeners', () async {
    final capture = await UserMediaCapture.startForTesting(
      _config,
      _unexpectedExit,
    );
    final error = expectLater(capture.frames.first, throwsStateError);
    capture.requestKeyframe();
    await error;
    await capture.stop();
  });
}
