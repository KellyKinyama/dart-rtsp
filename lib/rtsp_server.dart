// dart_rtsp — minimal RTSP/1.0 server (pure Dart, dart:io only).
//
// Transport: RTP/AVP/TCP;interleaved=0-1 (matches lib/final/rtsp_client.dart).
// Codec:     VP8/90000 by default (RFC 7741 §4.2 — simple-mode descriptor).
//            Pluggable via [FrameSource] for other codecs.
//
// URL contract (matches the client):
//   stream URL : rtsp://host:port/live.sdp
//   track URL  : rtsp://host:port/live.sdp/trackID=1
//
// Compat note: lib/final/rtsp_client.dart dispatches its next request based
// on `header.contains("DESCRIBE")` / `"SETUP"`. Standard RTSP responses do
// NOT echo the request method, so this server adds an `X-Request-Method`
// header to every response — that makes the client's substring matching
// deterministic without depending on which optional headers are present.

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

// ---------------------------------------------------------------------------
// FrameSource
// ---------------------------------------------------------------------------

/// One compressed frame the server hands to the RTP packetizer.
class EncodedFrame {
  /// Raw compressed frame bytes (VP8 bitstream, H.264 access unit, ...).
  final Uint8List data;

  /// 90 kHz RTP timestamp.
  final int timestamp90khz;

  const EncodedFrame(this.data, this.timestamp90khz);
}

/// Pluggable video source. Implementations decide where frames come from
/// (an .ivf file on loop, a live libvpx encoder, an ffmpeg pipe, ...).
abstract class FrameSource {
  /// Codec name as it should appear in `a=rtpmap` (e.g. `VP8`, `H264`).
  String get sdpEncodingName;

  /// RTP clock rate (Hz). 90000 for video.
  int get clockRate;

  /// Optional `a=fmtp:<pt> ...` parameters. Return `null` to omit.
  String? get sdpFmtp;

  /// Approximate frame interval in 90 kHz units (used as RTP timestamp step).
  int get rtpTickPerFrame;

  /// Open the source. Called on PLAY.
  Future<void> start();

  /// Close the source. Called on TEARDOWN / disconnect.
  Future<void> stop();

  /// Stream of encoded frames. The server takes care of RTP packetization.
  Stream<EncodedFrame> frames();
}

// ---------------------------------------------------------------------------
// IVF (VP8/VP9) frame source — pure Dart, no native deps.
// ---------------------------------------------------------------------------

/// Replays compressed frames from an IVF file as if they were arriving live.
/// Default codec is VP8. Loops by default.
class IvfFrameSource implements FrameSource {
  IvfFrameSource(this.file, {this.loop = true, this.fpsOverride});

  final File file;
  final bool loop;

  /// If set, overrides the fps field from the IVF header.
  final int? fpsOverride;

  RandomAccessFile? _raf;
  late int _width;
  late int _height;
  late int _fps;
  late String _fourcc;

  @override
  String get sdpEncodingName => _fourcc.startsWith('VP9') ? 'VP9' : 'VP8';

  @override
  int get clockRate => 90000;

  @override
  String? get sdpFmtp => null;

  @override
  int get rtpTickPerFrame => (90000 / _fps).round();

  @override
  Future<void> start() async {
    final raf = await file.open();
    final hdr = await raf.read(32);
    if (hdr.length < 32) {
      await raf.close();
      throw const FormatException('IVF: file too short');
    }
    final bd = ByteData.sublistView(hdr);
    if (bd.getUint32(0, Endian.little) != 0x46494B44) {
      await raf.close();
      throw const FormatException('IVF: missing DKIF magic');
    }
    _fourcc = String.fromCharCodes(hdr.sublist(8, 12));
    _width = bd.getUint16(12, Endian.little);
    _height = bd.getUint16(14, Endian.little);
    final headerFps = bd.getUint32(16, Endian.little);
    _fps = (fpsOverride ?? (headerFps == 0 ? 30 : headerFps)).clamp(1, 240);
    _raf = raf;
    stdout.writeln(
      '[ivf] $_fourcc ${_width}x$_height @ $_fps fps (${file.path})',
    );
  }

  @override
  Future<void> stop() async {
    final r = _raf;
    _raf = null;
    if (r != null) await r.close();
  }

  @override
  Stream<EncodedFrame> frames() async* {
    final ticksPerFrame = rtpTickPerFrame;
    final period = Duration(microseconds: (1000000 / _fps).round());
    var ts = 0;
    var nextDeadline = DateTime.now();

    while (_raf != null) {
      final raf = _raf!;
      final fhdr = await raf.read(12);
      if (fhdr.length < 12) {
        if (!loop) return;
        await raf.setPosition(32); // rewind past file header
        ts = 0;
        continue;
      }
      final bd = ByteData.sublistView(fhdr);
      final size = bd.getUint32(0, Endian.little);
      final body = await raf.read(size);
      if (body.length < size) {
        if (!loop) return;
        await raf.setPosition(32);
        ts = 0;
        continue;
      }

      // Real-time pacing.
      final now = DateTime.now();
      final wait = nextDeadline.difference(now);
      if (wait > Duration.zero) await Future<void>.delayed(wait);
      nextDeadline = nextDeadline.add(period);
      if (nextDeadline.isBefore(now)) nextDeadline = now.add(period);

      yield EncodedFrame(body, ts & 0xffffffff);
      ts = (ts + ticksPerFrame) & 0xffffffff;
    }
  }
}

// ---------------------------------------------------------------------------
// RTP / VP8 packetization (inline — no external package needed)
// ---------------------------------------------------------------------------

/// Build one or more 12-byte-header RTP packets carrying [frame].
/// Codec-specific payload prefix is supplied by [packetize].
Iterable<Uint8List> _rtpPackets({
  required Uint8List frame,
  required int ssrc,
  required int payloadType,
  required int timestamp,
  required int startSeq,
  required Uint8List Function({required bool isFirst, required Uint8List chunk})
  packetize,
  int maxPayloadSize = 1200,
}) sync* {
  if (frame.isEmpty) return;
  var offset = 0;
  var seq = startSeq & 0xffff;
  while (offset < frame.length) {
    final remaining = frame.length - offset;
    final chunkLen = remaining > maxPayloadSize ? maxPayloadSize : remaining;
    final isFirst = offset == 0;
    final isLast = offset + chunkLen >= frame.length;
    final chunk = Uint8List.sublistView(frame, offset, offset + chunkLen);

    final payload = packetize(isFirst: isFirst, chunk: chunk);
    final pkt = Uint8List(12 + payload.length);
    pkt[0] = 0x80; // V=2, P=0, X=0, CC=0
    pkt[1] = (isLast ? 0x80 : 0x00) | (payloadType & 0x7f);
    final bd = ByteData.sublistView(pkt);
    bd.setUint16(2, seq, Endian.big);
    bd.setUint32(4, timestamp & 0xffffffff, Endian.big);
    bd.setUint32(8, ssrc & 0xffffffff, Endian.big);
    pkt.setRange(12, 12 + payload.length, payload);
    yield pkt;

    offset += chunkLen;
    seq = (seq + 1) & 0xffff;
  }
}

/// VP8 (RFC 7741) single-byte payload descriptor:
/// X=0, R=0, N=0, S=isFirst, R=0, PartID=0.
Uint8List vp8Payload({required bool isFirst, required Uint8List chunk}) {
  final out = Uint8List(1 + chunk.length);
  out[0] = isFirst ? 0x10 : 0x00;
  out.setRange(1, out.length, chunk);
  return out;
}

// ---------------------------------------------------------------------------
// RtspServer
// ---------------------------------------------------------------------------

typedef FrameSourceFactory = FrameSource Function();

class _BindCancelled extends StateError {
  _BindCancelled() : super('RTSP server closed while binding');
}

class RtspServer {
  RtspServer({
    required this.frameSourceFactory,
    this.streamPath = '/live.sdp',
    this.payloadType = 96,
    this.userAgent = 'dart_rtsp/0.1',
  });

  /// Called once per RTSP session to build a fresh source.
  final FrameSourceFactory frameSourceFactory;

  /// URL path of the aggregate (e.g. `/live.sdp`). Track URL is
  /// `<streamPath>/trackID=1`.
  final String streamPath;

  final int payloadType;
  final String userAgent;

  ServerSocket? _serverSocket;
  final _sessions = <_RtspSession>{};
  Future<void>? _binding;
  Future<void>? _closeFuture;
  bool _closing = false;

  int? get boundPort => _serverSocket?.port;

  Future<void> bind(InternetAddress address, int port) {
    if (_serverSocket != null || _binding != null || _closing) {
      throw StateError('RTSP server is already running or closing');
    }
    final binding = _bindOnce(address, port);
    _binding = binding;
    binding.then<void>((_) {
      if (identical(_binding, binding)) _binding = null;
    }, onError: (Object _, StackTrace __) {
      if (identical(_binding, binding)) _binding = null;
    });
    return binding;
  }

  Future<void> _bindOnce(InternetAddress address, int port) async {
    final socket = await ServerSocket.bind(address, port, shared: false);
    if (_closing) {
      await socket.close();
      throw _BindCancelled();
    }
    _serverSocket = socket;
    stdout.writeln(
      '[rtsp] listening on rtsp://${address.address}:${_serverSocket!.port}$streamPath',
    );
    _serverSocket!.listen(
      _onClient,
      onError: (Object e, StackTrace st) {
        stderr.writeln('[rtsp] accept error: $e\n$st');
      },
    );
  }

  Future<void> close() {
    if (_closeFuture != null) return _closeFuture!;
    _closing = true;
    final closing = _closeOnce();
    _closeFuture = closing;
    closing.then<void>((_) {
      _closing = false;
      _closeFuture = null;
    }, onError: (Object _, StackTrace __) {
      // Do not reopen a server whose sessions may not have shut down.
    });
    return closing;
  }

  Future<void> _closeOnce() async {
    try {
      await _binding;
    } on _BindCancelled {
      // close() cancelled a pending bind and its socket is already closed.
    }
    final server = _serverSocket;
    _serverSocket = null;
    await server?.close();
    await Future.wait(_sessions.toList().map((session) => session.close()));
  }

  void _onClient(Socket socket) {
    if (_closing) {
      socket.destroy();
      return;
    }
    late final _RtspSession session;
    session = _RtspSession(
      socket: socket,
      streamPath: streamPath,
      payloadType: payloadType,
      frameSourceFactory: frameSourceFactory,
      userAgent: userAgent,
      onClosed: () => _sessions.remove(session),
    );
    _sessions.add(session);
    session.run();
  }
}

class _RtspSession {
  _RtspSession({
    required this.socket,
    required this.streamPath,
    required this.payloadType,
    required this.frameSourceFactory,
    required this.userAgent,
    required this.onClosed,
  });

  final Socket socket;
  final String streamPath;
  final int payloadType;
  final FrameSourceFactory frameSourceFactory;
  final String userAgent;
  final void Function() onClosed;

  final BytesBuilder _rx = BytesBuilder(copy: false);
  final String sessionId = Random()
      .nextInt(0x7fffffff)
      .toRadixString(16)
      .padLeft(8, '0');
  final int ssrc = Random().nextInt(0x7fffffff) | 1;

  bool _setupDone = false;
  bool _playing = false;
  int _rtpChannel = 0;
  int _rtcpChannel = 1;
  int _seq = Random().nextInt(0x10000);

  FrameSource? _source;
  StreamSubscription<EncodedFrame>? _frameSub;
  bool _closed = false;
  bool _playStarting = false;
  Future<void>? _closing;
  final _pendingOperations = <Future<void>>{};

  // Captured up front: remoteAddress throws once the socket is closed, and
  // _cleanup logs after TEARDOWN has already closed it.
  late final String _peer =
      '${socket.remoteAddress.address}:${socket.remotePort}';

  void run() {
    _peer; // resolve while the socket is open
    stdout.writeln('[rtsp] client connected: $_peer');
    socket.listen(
      _onData,
      onDone: _cleanup,
      onError: (Object e, StackTrace st) {
        stderr.writeln('[rtsp] $_peer socket error: $e');
        _cleanup();
      },
      cancelOnError: true,
    );
  }

  Future<void> close() => _cleanup();

  Future<void> _cleanup() => _closing ??= _cleanupOnce();

  Future<void> _cleanupOnce() async {
    _closed = true;
    stdout.writeln('[rtsp] client gone: $_peer');
    try {
      try {
        await Future.wait(_pendingOperations.toList());
      } finally {
        try {
          await _frameSub?.cancel();
        } finally {
          _frameSub = null;
          await _source?.stop();
          _source = null;
        }
      }
    } finally {
      socket.destroy();
      onClosed();
    }
  }

  void _track(Future<void> operation) {
    late final Future<void> tracked;
    tracked = operation.then(
      (_) {
        _pendingOperations.remove(tracked);
      },
      onError: (Object error, StackTrace stack) {
        _pendingOperations.remove(tracked);
        stderr.writeln('[rtsp] $_peer request failed: $error\n$stack');
        _cleanup();
      },
    );
    _pendingOperations.add(tracked);
  }

  void _onData(Uint8List data) {
    _rx.add(data);
    while (true) {
      final buf = _rx.toBytes();
      if (buf.isEmpty) {
        _rx.clear();
        return;
      }
      // Inbound interleaved frames (RTCP from client) — discard.
      if (buf[0] == 0x24) {
        if (buf.length < 4) {
          _rx
            ..clear()
            ..add(buf);
          return;
        }
        final len = (buf[2] << 8) | buf[3];
        if (buf.length < 4 + len) {
          _rx
            ..clear()
            ..add(buf);
          return;
        }
        _rx
          ..clear()
          ..add(Uint8List.sublistView(buf, 4 + len));
        continue;
      }
      final hdrEnd = _findCrlfCrlf(buf);
      if (hdrEnd < 0) {
        _rx
          ..clear()
          ..add(buf);
        return;
      }
      final headerText = utf8.decode(
        Uint8List.sublistView(buf, 0, hdrEnd),
        allowMalformed: true,
      );
      final lines = headerText.split('\r\n');
      final reqLine = lines.first.split(' ');
      if (reqLine.length < 3) {
        _rx
          ..clear()
          ..add(Uint8List.sublistView(buf, hdrEnd + 4));
        continue;
      }
      final method = reqLine[0].toUpperCase();
      final uri = reqLine[1];
      final headers = <String, String>{};
      for (final l in lines.skip(1)) {
        final i = l.indexOf(':');
        if (i <= 0) continue;
        headers[l.substring(0, i).trim().toLowerCase()] = l
            .substring(i + 1)
            .trim();
      }
      final cl = int.tryParse(headers['content-length'] ?? '0') ?? 0;
      final total = hdrEnd + 4 + cl;
      if (buf.length < total) {
        _rx
          ..clear()
          ..add(buf);
        return;
      }
      _rx
        ..clear()
        ..add(Uint8List.sublistView(buf, total));

      _handleRequest(method, uri, headers);
    }
  }

  static int _findCrlfCrlf(Uint8List b) {
    for (var i = 0; i + 3 < b.length; i++) {
      if (b[i] == 0x0d &&
          b[i + 1] == 0x0a &&
          b[i + 2] == 0x0d &&
          b[i + 3] == 0x0a) {
        return i;
      }
    }
    return -1;
  }

  void _handleRequest(String method, String uri, Map<String, String> headers) {
    final cseq = headers['cseq'] ?? '0';
    stdout.writeln('[rtsp] $_peer -> $method $uri (CSeq=$cseq)');
    switch (method) {
      case 'OPTIONS':
        _respond(
          cseq,
          200,
          'OK',
          method: method,
          extra: {
            'Public':
                'OPTIONS, DESCRIBE, SETUP, PLAY, PAUSE, TEARDOWN, GET_PARAMETER',
          },
        );
        break;
      case 'DESCRIBE':
        _track(_handleDescribe(cseq, uri));
        break;
      case 'SETUP':
        _handleSetup(cseq, headers);
        break;
      case 'PLAY':
        _track(_handlePlay(cseq));
        break;
      case 'PAUSE':
        _frameSub?.pause();
        _respond(
          cseq,
          200,
          'OK',
          method: method,
          extra: {'Session': sessionId},
        );
        break;
      case 'TEARDOWN':
        _respond(
          cseq,
          200,
          'OK',
          method: method,
          extra: {'Session': sessionId},
        );
        _cleanup();
        break;
      case 'GET_PARAMETER':
        _respond(
          cseq,
          200,
          'OK',
          method: method,
          extra: {'Session': sessionId},
        );
        break;
      default:
        _respond(cseq, 501, 'Not Implemented', method: method);
    }
  }

  Future<void> _handleDescribe(String cseq, String uri) async {
    // Open a fresh source just to read codec metadata (needed for SDP).
    final probe = frameSourceFactory();
    try {
      await probe.start();
    } catch (e) {
      await probe.stop();
      if (_closed) return;
      _respond(
        cseq,
        500,
        'Internal Server Error',
        method: 'DESCRIBE',
        body: 'frame source open failed: $e\r\n',
        contentType: 'text/plain',
      );
      return;
    }
    if (_closed) {
      await probe.stop();
      return;
    }
    final encName = probe.sdpEncodingName;
    final rate = probe.clockRate;
    final fmtp = probe.sdpFmtp;
    await probe.stop();

    final origin =
        '- ${DateTime.now().millisecondsSinceEpoch} 1 IN IP4 ${socket.address.address}';
    final sdp = StringBuffer()
      ..writeln('v=0')
      ..writeln('o=$origin')
      ..writeln('s=dart_rtsp')
      ..writeln('c=IN IP4 0.0.0.0')
      ..writeln('t=0 0')
      ..writeln('a=tool:$userAgent')
      ..writeln('m=video 0 RTP/AVP $payloadType')
      ..writeln('a=rtpmap:$payloadType $encName/$rate')
      ..writeln('a=control:trackID=1')
      ..writeln('a=sendonly');
    if (fmtp != null && fmtp.isNotEmpty) {
      sdp.writeln('a=fmtp:$payloadType $fmtp');
    }
    _respond(
      cseq,
      200,
      'OK',
      method: 'DESCRIBE',
      contentType: 'application/sdp',
      extra: {'Content-Base': uri.endsWith('/') ? uri : '$uri/'},
      body: sdp.toString().replaceAll('\n', '\r\n'),
    );
  }

  void _handleSetup(String cseq, Map<String, String> headers) {
    final transport = headers['transport'] ?? '';
    final tcp = transport.contains('TCP') && transport.contains('interleaved');
    if (!tcp) {
      _respond(
        cseq,
        461,
        'Unsupported Transport',
        method: 'SETUP',
        body: 'Only RTP/AVP/TCP;interleaved=X-Y is supported.\r\n',
        contentType: 'text/plain',
      );
      return;
    }
    final m = RegExp(r'interleaved=(\d+)-(\d+)').firstMatch(transport);
    if (m != null) {
      _rtpChannel = int.parse(m.group(1)!);
      _rtcpChannel = int.parse(m.group(2)!);
    }
    _setupDone = true;
    _respond(
      cseq,
      200,
      'OK',
      method: 'SETUP',
      extra: {
        'Transport':
            'RTP/AVP/TCP;unicast;interleaved=$_rtpChannel-$_rtcpChannel',
        'Session': '$sessionId;timeout=60',
      },
    );
  }

  Future<void> _handlePlay(String cseq) async {
    if (!_setupDone) {
      _respond(cseq, 455, 'Method Not Valid In This State', method: 'PLAY');
      return;
    }
    if (_playing) {
      _respond(
        cseq,
        200,
        'OK',
        method: 'PLAY',
        extra: {'Session': sessionId, 'Range': 'npt=0.000-'},
      );
      return;
    }
    if (_playStarting) {
      _respond(cseq, 455, 'Method Not Valid In This State', method: 'PLAY');
      return;
    }
    _playStarting = true;
    try {
      await _startPlayback(cseq);
    } finally {
      _playStarting = false;
    }
  }

  Future<void> _startPlayback(String cseq) async {
    final src = frameSourceFactory();
    try {
      await src.start();
    } catch (e) {
      await src.stop();
      if (_closed) return;
      _respond(
        cseq,
        500,
        'Internal Server Error',
        method: 'PLAY',
        body: 'frame source open failed: $e\r\n',
        contentType: 'text/plain',
      );
      return;
    }
    if (_closed) {
      await src.stop();
      return;
    }
    _source = src;
    _playing = true;

    _respond(
      cseq,
      200,
      'OK',
      method: 'PLAY',
      extra: {
        'Session': sessionId,
        'Range': 'npt=0.000-',
        'RTP-Info': 'url=$streamPath/trackID=1;seq=$_seq;rtptime=0',
      },
    );

    _frameSub = src.frames().listen(
      (f) {
        final pkts = _rtpPackets(
          frame: f.data,
          ssrc: ssrc,
          payloadType: payloadType,
          timestamp: f.timestamp90khz,
          startSeq: _seq,
          packetize: vp8Payload,
        );
        for (final p in pkts) {
          _writeInterleaved(_rtpChannel, p);
          _seq = (_seq + 1) & 0xffff;
        }
      },
      onError: (Object e, StackTrace st) {
        stderr.writeln('[rtsp] $_peer frame error: $e');
        _cleanup();
      },
      onDone: () {
        stdout.writeln('[rtsp] $_peer source EOF');
        _cleanup();
      },
    );
  }

  void _writeInterleaved(int channel, Uint8List rtp) {
    if (rtp.length > 0xffff) return; // skip oversize
    final header = Uint8List(4);
    header[0] = 0x24; // '$'
    header[1] = channel & 0xff;
    header[2] = (rtp.length >> 8) & 0xff;
    header[3] = rtp.length & 0xff;
    try {
      socket.add(header);
      socket.add(rtp);
    } catch (_) {
      _cleanup();
    }
  }

  void _respond(
    String cseq,
    int status,
    String reason, {
    required String method,
    Map<String, String> extra = const {},
    String? contentType,
    String body = '',
  }) {
    final sb = StringBuffer('RTSP/1.0 $status $reason\r\n')
      ..write('CSeq: $cseq\r\n')
      ..write('Server: $userAgent\r\n')
      // Echo the method so the client's substring-based dispatcher
      // (see lib/final/rtsp_client.dart) can route the response.
      ..write('X-Request-Method: $method\r\n');
    extra.forEach((k, v) => sb.write('$k: $v\r\n'));
    if (body.isNotEmpty) {
      sb
        ..write('Content-Type: ${contentType ?? 'text/plain'}\r\n')
        ..write('Content-Length: ${body.length}\r\n');
    }
    sb.write('\r\n');
    if (body.isNotEmpty) sb.write(body);
    try {
      socket.write(sb.toString());
    } catch (_) {}
  }
}
