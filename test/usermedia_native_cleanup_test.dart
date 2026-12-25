import 'dart:async';
import 'dart:ffi';
import 'dart:io';

import 'package:dart_rtsp/server/usermedia_capture.dart';
import 'package:dart_rtsp/usermedia_vp8_source.dart';
import 'package:test/test.dart';

void main() {
  final path = Platform.environment['RTSP_TEST_FAKE_LIBRARY'];

  test(
    'real capture worker confirms native close before stop returns',
    () async {
      final lib = DynamicLibrary.open(path!);
      final opens = lib.lookupFunction<Int32 Function(), int Function()>(
        'fake_opens',
      );
      final closes = lib.lookupFunction<Int32 Function(), int Function()>(
        'fake_closes',
      );
      final closeStarted = lib.lookupFunction<Int32 Function(), int Function()>(
        'fake_close_started',
      );
      final holdClose = lib
          .lookupFunction<Void Function(Int32), void Function(int)>(
            'fake_hold_close',
          );
      final failRead = lib
          .lookupFunction<Void Function(Int32), void Function(int)>(
            'fake_fail_read',
          );
      final readStarted = lib.lookupFunction<Int32 Function(), int Function()>(
        'fake_read_started',
      );
      final holdRead = lib
          .lookupFunction<Void Function(Int32), void Function(int)>(
            'fake_hold_read',
          );

      final openedBefore = opens();
      final closedBefore = closes();
      final startedBefore = closeStarted();
      holdClose(1);
      final capture = await UserMediaCapture.start(
        CaptureConfig(
          codec: CaptureCodec.vp8,
          libraryPath: path,
          width: 320,
          height: 240,
        ),
      );
      var stopped = false;
      final stopping = capture.stop().then((_) => stopped = true);
      try {
        final deadline = DateTime.now().add(const Duration(seconds: 5));
        while (closeStarted() == startedBefore) {
          if (DateTime.now().isAfter(deadline)) {
            throw TimeoutException('Native close was not called');
          }
          await Future<void>.delayed(const Duration(milliseconds: 5));
        }
        expect(stopped, isFalse);
        expect(closes(), closedBefore);
      } finally {
        holdClose(0);
        await stopping;
      }
      expect(opens(), openedBefore + 1);
      expect(closes(), closedBefore + 1);

      failRead(1);
      try {
        await expectLater(
          UserMediaCapture.start(
            CaptureConfig(
              codec: CaptureCodec.vp8,
              libraryPath: path,
              width: 320,
              height: 240,
            ),
          ),
          throwsA(
            isA<StateError>().having(
              (error) => error.message,
              'message',
              contains('camera read failed'),
            ),
          ),
        );
        expect(opens(), openedBefore + 2);
        expect(closes(), closedBefore + 2);
      } finally {
        failRead(0);
      }

      final readsBefore = readStarted();
      holdRead(1);
      final camera = UserMediaVp8Camera(
        libraryPath: path,
        width: 320,
        height: 240,
      );
      final start = expectLater(
        camera.newSource().start(),
        throwsA(isA<CaptureStartCancelled>()),
      );
      try {
        final deadline = DateTime.now().add(const Duration(seconds: 5));
        while (readStarted() == readsBefore) {
          if (DateTime.now().isAfter(deadline)) {
            throw TimeoutException('Native read was not called');
          }
          await Future<void>.delayed(const Duration(milliseconds: 5));
        }
        final closing = camera.close();
        holdRead(0);
        await start;
        await closing.timeout(const Duration(seconds: 5));
      } finally {
        holdRead(0);
        await camera.close();
      }
      expect(opens(), openedBefore + 3);
      expect(closes(), closedBefore + 3);
    },
    skip: path == null
        ? 'Set RTSP_TEST_FAKE_LIBRARY to the compiled fake library'
        : false,
  );
}
