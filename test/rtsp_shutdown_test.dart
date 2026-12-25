import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dart_rtsp/rtsp_server.dart';
import 'package:dart_rtsp/vp8_rtsp_client.dart';
import 'package:test/test.dart';

class _Source implements FrameSource {
  _Source({this.gate, this.frame, this.startError, this.stopError});

  final Future<void>? gate;
  final Uint8List? frame;
  final Object? startError;
  final Object? stopError;
  final started = Completer<void>();
  int stops = 0;
  final controller = StreamController<EncodedFrame>.broadcast();

  @override
  String get sdpEncodingName => 'VP8';
  @override
  int get clockRate => 90000;
  @override
  String? get sdpFmtp => null;
  @override
  int get rtpTickPerFrame => 3000;
  @override
  Future<void> start() async {
    started.complete();
    await gate;
    if (startError != null) throw startError!;
  }

  @override
  Future<void> stop() async {
    stops++;
    await controller.close();
    if (stopError != null) throw stopError!;
  }

  @override
  Stream<EncodedFrame> frames() {
    final value = frame;
    if (value != null) {
      scheduleMicrotask(() => controller.add(EncodedFrame(value, 90000)));
    }
    return controller.stream;
  }
}

void main() {
  test('closing during bind closes the pending socket before returning', () async {
    final server = RtspServer(frameSourceFactory: _Source.new);
    final binding = expectLater(
      server.bind(InternetAddress.loopbackIPv4, 0),
      throwsStateError,
    );
    final closing = server.close();
    await binding;
    await closing;
    expect(server.boundPort, isNull);
    await server.bind(InternetAddress.loopbackIPv4, 0);
    await server.close();
  });

  test('VP8 frames transfer over RTSP and the server stops cleanly', () async {
    final bytes = Uint8List.fromList(List.generate(2400, (i) => i % 256));
    // DESCRIBE probes and stops a separate source before PLAY.
    final sources = <_Source>[];
    final actualServer = RtspServer(
      frameSourceFactory: () {
        final next = _Source(frame: bytes);
        sources.add(next);
        return next;
      },
    );
    await actualServer.bind(InternetAddress.loopbackIPv4, 0);
    final hub = Vp8Hub();
    final received = hub.subscribe().first;
    final client = RtspVp8Client(
      url: 'rtsp://127.0.0.1:${actualServer.boundPort}/live.sdp',
      hub: hub,
    );
    final running = client.run();
    final frame = await received.timeout(const Duration(seconds: 5));
    expect(frame.data, bytes);
    await actualServer.close();
    await running.timeout(const Duration(seconds: 5));
    await hub.close();
    expect(sources.map((source) => source.stops), [1, 1]);
  });

  test(
    'closing the server disconnects a client and stops its source',
    () async {
      final source = _Source();
      final server = RtspServer(frameSourceFactory: () => source);
      await server.bind(InternetAddress.loopbackIPv4, 0);
      final socket = await Socket.connect(
        InternetAddress.loopbackIPv4,
        server.boundPort!,
      );
      final closed = Completer<void>();
      var responses = '';
      socket.listen(
        (data) => responses += utf8.decode(data),
        onDone: closed.complete,
      );
      socket.write(
        'SETUP rtsp://127.0.0.1/live.sdp/trackID=1 RTSP/1.0\r\n'
        'CSeq: 1\r\nTransport: RTP/AVP/TCP;unicast;interleaved=0-1\r\n\r\n',
      );
      await _waitUntil(() => responses.contains('CSeq: 1'));
      socket.write(
        'PLAY rtsp://127.0.0.1/live.sdp RTSP/1.0\r\nCSeq: 2\r\n\r\n',
      );
      await _waitUntil(() => responses.contains('CSeq: 2'));
      await server.close();
      await closed.future.timeout(const Duration(seconds: 3));
      expect(source.stops, 1);
      expect(server.boundPort, isNull);
      socket.destroy();
    },
  );

  test('closing waits for an in-flight source start and releases it', () async {
    final gate = Completer<void>();
    final source = _Source(gate: gate.future);
    final server = RtspServer(frameSourceFactory: () => source);
    await server.bind(InternetAddress.loopbackIPv4, 0);
    final socket = await Socket.connect(
      InternetAddress.loopbackIPv4,
      server.boundPort!,
    );
    var responses = '';
    socket.listen((data) => responses += utf8.decode(data));
    socket.write(
      'SETUP rtsp://127.0.0.1/live.sdp/trackID=1 RTSP/1.0\r\n'
      'CSeq: 1\r\nTransport: RTP/AVP/TCP;unicast;interleaved=0-1\r\n\r\n',
    );
    await _waitUntil(() => responses.contains('CSeq: 1'));
    socket.write('PLAY rtsp://127.0.0.1/live.sdp RTSP/1.0\r\nCSeq: 2\r\n\r\n');
    await source.started.future.timeout(const Duration(seconds: 3));
    var finished = false;
    final closing = server.close().then((_) => finished = true);
    expect(() => server.bind(InternetAddress.loopbackIPv4, 0), throwsStateError);
    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(finished, isFalse);
    gate.complete();
    await closing.timeout(const Duration(seconds: 3));
    expect(source.stops, 1);
    socket.destroy();
  });

  test('pipelined PLAY requests cannot leak a second source', () async {
    final gate = Completer<void>();
    final source = _Source(gate: gate.future);
    var sources = 0;
    final server = RtspServer(frameSourceFactory: () {
      sources++;
      return source;
    });
    await server.bind(InternetAddress.loopbackIPv4, 0);
    final socket = await Socket.connect(
      InternetAddress.loopbackIPv4,
      server.boundPort!,
    );
    var responses = '';
    socket.listen((data) => responses += utf8.decode(data));
    socket.write(
      'SETUP rtsp://127.0.0.1/live.sdp/trackID=1 RTSP/1.0\r\n'
      'CSeq: 1\r\nTransport: RTP/AVP/TCP;unicast;interleaved=0-1\r\n\r\n',
    );
    await _waitUntil(() => responses.contains('CSeq: 1'));
    socket.write(
      'PLAY rtsp://127.0.0.1/live.sdp RTSP/1.0\r\nCSeq: 2\r\n\r\n'
      'PLAY rtsp://127.0.0.1/live.sdp RTSP/1.0\r\nCSeq: 3\r\n\r\n',
    );
    await source.started.future.timeout(const Duration(seconds: 3));
    await _waitUntil(() => responses.contains('CSeq: 3'));
    expect(responses, contains('455 Method Not Valid In This State'));
    expect(sources, 1);
    gate.complete();
    await _waitUntil(() => responses.contains('CSeq: 2'));
    await server.close();
    expect(source.stops, 1);
    socket.destroy();
  });

  test('failed PLAY releases its source', () async {
    final source = _Source(startError: StateError('camera unavailable'));
    final server = RtspServer(frameSourceFactory: () => source);
    await server.bind(InternetAddress.loopbackIPv4, 0);
    final socket = await Socket.connect(
      InternetAddress.loopbackIPv4,
      server.boundPort!,
    );
    var responses = '';
    socket.listen((data) => responses += utf8.decode(data));
    socket.write(
      'SETUP rtsp://127.0.0.1/live.sdp/trackID=1 RTSP/1.0\r\n'
      'CSeq: 1\r\nTransport: RTP/AVP/TCP;unicast;interleaved=0-1\r\n\r\n',
    );
    await _waitUntil(() => responses.contains('CSeq: 1'));
    socket.write('PLAY rtsp://127.0.0.1/live.sdp RTSP/1.0\r\nCSeq: 2\r\n\r\n');
    await _waitUntil(() => responses.contains('CSeq: 2'));
    expect(responses, contains('500 Internal Server Error'));
    expect(source.stops, 1);
    await server.close();
    socket.destroy();
  });

  test('source stop failure still closes the socket and fails shutdown',
      () async {
    final source = _Source(stopError: StateError('camera stop failed'));
    final server = RtspServer(frameSourceFactory: () => source);
    await server.bind(InternetAddress.loopbackIPv4, 0);
    final socket = await Socket.connect(
      InternetAddress.loopbackIPv4,
      server.boundPort!,
    );
    final closed = Completer<void>();
    var responses = '';
    socket.listen(
      (data) => responses += utf8.decode(data),
      onDone: closed.complete,
      onError: (Object _) => closed.complete(),
    );
    socket.write(
      'SETUP rtsp://127.0.0.1/live.sdp/trackID=1 RTSP/1.0\r\n'
      'CSeq: 1\r\nTransport: RTP/AVP/TCP;unicast;interleaved=0-1\r\n\r\n',
    );
    await _waitUntil(() => responses.contains('CSeq: 1'));
    socket.write('PLAY rtsp://127.0.0.1/live.sdp RTSP/1.0\r\nCSeq: 2\r\n\r\n');
    await _waitUntil(() => responses.contains('CSeq: 2'));
    await expectLater(server.close(), throwsStateError);
    await closed.future.timeout(const Duration(seconds: 3));
    expect(() => server.bind(InternetAddress.loopbackIPv4, 0), throwsStateError);
    await expectLater(server.close(), throwsStateError);
    socket.destroy();
  });
}

Future<void> _waitUntil(bool Function() condition) async {
  final deadline = DateTime.now().add(const Duration(seconds: 3));
  while (!condition()) {
    if (DateTime.now().isAfter(deadline)) {
      throw TimeoutException('No RTSP response');
    }
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
}
