// VP8 RTSP client + frame hub. Connects to an RTSP server via TCP-interleaved
// transport, depacketizes RFC-7741 VP8 RTP into whole compressed frames, and
// broadcasts them on a [Vp8Hub] for per-viewer fan-out.

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

/// One whole compressed VP8 frame.
class Vp8Frame {
  final Uint8List data;

  /// 90 kHz RTP timestamp from the source.
  final int timestamp90khz;

  /// True if this is a VP8 keyframe (bit 0 of the first byte == 0).
  bool get isKeyframe => data.isNotEmpty && (data[0] & 0x01) == 0;

  const Vp8Frame(this.data, this.timestamp90khz);
}

/// Broadcast bus. Each subscriber gets a copy of every frame, with the most
/// recent keyframe replayed immediately on subscribe so browsers can sync.
class Vp8Hub {
  Vp8Hub({this.name = ''});
  final String name;

  final _subs = <StreamController<Vp8Frame>>{};
  Vp8Frame? _lastKeyframe;

  Stream<Vp8Frame> subscribe() {
    final ctl = StreamController<Vp8Frame>(sync: true);
    ctl.onCancel = () => _subs.remove(ctl);
    _subs.add(ctl);
    final kf = _lastKeyframe;
    if (kf != null) {
      scheduleMicrotask(() {
        if (!ctl.isClosed) ctl.add(kf);
      });
    }
    return ctl.stream;
  }

  void publish(Vp8Frame f) {
    if (f.isKeyframe) _lastKeyframe = f;
    for (final s in _subs.toList()) {
      if (!s.isClosed) s.add(f);
    }
  }

  Future<void> close() async {
    for (final s in _subs.toList()) {
      await s.close();
    }
    _subs.clear();
  }
}

/// Minimal RTSP/1.0 client. TCP-interleaved transport, no auth. VP8 only.
class RtspVp8Client {
  RtspVp8Client({required this.url, required this.hub, this.logTag = 'rtsp'});

  final String url;
  final Vp8Hub hub;
  final String logTag;

  late Socket _socket;
  Uri get _uri => Uri.parse(url);

  int _cseq = 0;
  String? _session;
  String _trackUrl = '';
  int _videoPt = 96;
  static const int _chRtp = 0;
  static const int _chRtcp = 1;

  // Reassembly state.
  final _chunks = <Uint8List>[];
  int _frameBytes = 0;
  int? _frameTs;

  final _rx = BytesBuilder(copy: false);
  final _pending = <int, Completer<_RtspResponse>>{};

  void _log(String msg) => stdout.writeln('[$logTag] $msg');
  void _err(String msg) => stderr.writeln('[$logTag] $msg');

  /// Run forever, reconnecting with back-off on any error.
  Future<void> runForever() async {
    while (true) {
      try {
        await run();
      } catch (e) {
        _err('crashed: $e');
      }
      _err('reconnecting in 3s ...');
      await Future<void>.delayed(const Duration(seconds: 3));
    }
  }

  Future<void> run() async {
    final u = _uri;
    final port = u.hasPort ? u.port : 554;
    _log('connecting to ${u.host}:$port ...');
    _socket = await Socket.connect(
      u.host,
      port,
      timeout: const Duration(seconds: 10),
    );

    final done = Completer<void>();
    _socket.listen(
      _onBytes,
      onDone: () {
        _log('socket closed');
        if (!done.isCompleted) done.complete();
      },
      onError: (Object e) {
        _err('socket error: $e');
        if (!done.isCompleted) done.completeError(e);
      },
      cancelOnError: true,
    );

    final base =
        '${u.scheme}://${u.host}:$port${u.path}${u.hasQuery ? '?${u.query}' : ''}';

    await _request('OPTIONS', base);
    final desc = await _request(
      'DESCRIBE',
      base,
      headers: {'Accept': 'application/sdp'},
    );
    if (desc.status != 200) {
      throw StateError('DESCRIBE failed: ${desc.status} ${desc.reason}');
    }
    _parseSdp(
      desc.body,
      baseUrl:
          desc.headers['content-base'] ??
          (base.endsWith('/') ? base : '$base/'),
    );
    if (_trackUrl.isEmpty) {
      throw StateError('No VP8 video track in SDP');
    }
    _log('video PT=$_videoPt control=$_trackUrl');

    final setup = await _request(
      'SETUP',
      _trackUrl,
      headers: {
        'Transport': 'RTP/AVP/TCP;unicast;interleaved=$_chRtp-$_chRtcp',
      },
    );
    if (setup.status != 200) {
      throw StateError('SETUP failed: ${setup.status} ${setup.reason}');
    }
    _session = setup.headers['session']?.split(';').first.trim();
    _log('session=$_session');

    final play = await _request('PLAY', base, headers: {'Range': 'npt=0.000-'});
    if (play.status != 200) {
      throw StateError('PLAY failed: ${play.status} ${play.reason}');
    }
    _log('PLAY OK — receiving VP8');

    final keepalive = Timer.periodic(const Duration(seconds: 30), (_) async {
      try {
        await _request(
          'GET_PARAMETER',
          base,
        ).timeout(const Duration(seconds: 10));
      } catch (_) {}
    });

    try {
      await done.future;
    } finally {
      keepalive.cancel();
      try {
        _socket.destroy();
      } catch (_) {}
    }
  }

  Future<_RtspResponse> _request(
    String method,
    String target, {
    Map<String, String> headers = const {},
  }) {
    _cseq++;
    final cseq = _cseq;
    final h = <String, String>{
      'CSeq': '$cseq',
      'User-Agent': 'dart_rtsp_vp8_client/0.1',
      ...headers,
    };
    if (_session != null) h.putIfAbsent('Session', () => _session!);
    final sb = StringBuffer('$method $target RTSP/1.0\r\n');
    h.forEach((k, v) => sb.write('$k: $v\r\n'));
    sb.write('\r\n');
    _socket.write(sb.toString());
    final c = Completer<_RtspResponse>();
    _pending[cseq] = c;
    return c.future;
  }

  void _onBytes(Uint8List data) {
    _rx.add(data);
    while (true) {
      final buf = _rx.toBytes();
      if (buf.isEmpty) {
        _rx.clear();
        return;
      }
      if (buf[0] == 0x24) {
        if (buf.length < 4) {
          _rx
            ..clear()
            ..add(buf);
          return;
        }
        final ch = buf[1];
        final len = (buf[2] << 8) | buf[3];
        if (buf.length < 4 + len) {
          _rx
            ..clear()
            ..add(buf);
          return;
        }
        final rtp = Uint8List.sublistView(buf, 4, 4 + len);
        _onRtp(ch, rtp);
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
      final body = cl == 0
          ? ''
          : utf8.decode(
              Uint8List.sublistView(buf, hdrEnd + 4, total),
              allowMalformed: true,
            );
      final firstLine = lines.first.split(' ');
      final status =
          int.tryParse(firstLine.length > 1 ? firstLine[1] : '0') ?? 0;
      final reason = firstLine.length > 2 ? firstLine.sublist(2).join(' ') : '';
      final cseq = int.tryParse(headers['cseq'] ?? '0') ?? 0;
      final resp = _RtspResponse(
        status: status,
        reason: reason,
        headers: headers,
        body: body,
      );
      _log('<- $status $reason (CSeq=$cseq, ${body.length}B body)');
      final c = _pending.remove(cseq);
      if (c != null && !c.isCompleted) c.complete(resp);
      _rx
        ..clear()
        ..add(Uint8List.sublistView(buf, total));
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

  void _onRtp(int channel, Uint8List rtp) {
    if (channel != _chRtp) return;
    if (rtp.length < 12) return;
    final marker = (rtp[1] & 0x80) != 0;
    final pt = rtp[1] & 0x7f;
    if (pt != _videoPt) return;
    final ts = ByteData.sublistView(rtp).getUint32(4, Endian.big);
    final cc = rtp[0] & 0x0f;
    final ext = (rtp[0] & 0x10) != 0;
    var headerLen = 12 + 4 * cc;
    if (ext && rtp.length >= headerLen + 4) {
      final extLen = ByteData.sublistView(
        rtp,
      ).getUint16(headerLen + 2, Endian.big);
      headerLen += 4 + 4 * extLen;
    }
    if (rtp.length <= headerLen) return;

    // RFC 7741 §4.2 — strip 1-byte payload descriptor. Extended descriptor
    // (X bit) is not used by our server but handle it defensively.
    var payloadOff = headerLen;
    final desc = rtp[payloadOff];
    payloadOff++;
    if ((desc & 0x80) != 0 && rtp.length > payloadOff) {
      final x = rtp[payloadOff];
      payloadOff++;
      if ((x & 0x80) != 0) payloadOff++; // I bit
      if ((x & 0x40) != 0) payloadOff++; // L bit
      if ((x & 0x30) != 0) payloadOff++; // T or K bits
    }
    if (rtp.length <= payloadOff) return;
    final chunk = Uint8List.sublistView(rtp, payloadOff);

    if (_frameTs != null && _frameTs != ts) _flushFrame();
    _frameTs = ts;
    _chunks.add(chunk);
    _frameBytes += chunk.length;
    if (marker) _flushFrame();
  }

  void _flushFrame() {
    if (_chunks.isEmpty || _frameTs == null) {
      _chunks.clear();
      _frameBytes = 0;
      _frameTs = null;
      return;
    }
    final out = Uint8List(_frameBytes);
    var off = 0;
    for (final c in _chunks) {
      out.setRange(off, off + c.length, c);
      off += c.length;
    }
    final f = Vp8Frame(out, _frameTs!);
    _chunks.clear();
    _frameBytes = 0;
    _frameTs = null;
    hub.publish(f);
  }

  void _parseSdp(String body, {required String baseUrl}) {
    String? trackControl;
    int? pt;
    var inVideo = false;
    final base = baseUrl.endsWith('/') ? baseUrl : '$baseUrl/';
    for (final raw in body.split(RegExp(r'\r?\n'))) {
      final line = raw.trim();
      if (line.startsWith('m=')) {
        inVideo = line.startsWith('m=video');
        if (inVideo) {
          final parts = line.split(' ');
          if (parts.length >= 4) pt = int.tryParse(parts[3]);
        }
        continue;
      }
      if (!inVideo) continue;
      if (line.startsWith('a=control:')) {
        final v = line.substring('a=control:'.length).trim();
        if (v == '*' || v.isEmpty) {
          trackControl = baseUrl;
        } else if (v.startsWith('rtsp://')) {
          trackControl = v;
        } else {
          trackControl = '$base$v';
        }
      } else if (line.startsWith('a=rtpmap:')) {
        final m = RegExp(r'^a=rtpmap:(\d+)\s+([^/]+)/(\d+)').firstMatch(line);
        if (m != null && pt != null && int.parse(m.group(1)!) == pt) {
          if (m.group(2)!.toUpperCase() != 'VP8') {
            _err('WARNING: codec is ${m.group(2)}, not VP8');
          }
        }
      }
    }
    if (trackControl != null) _trackUrl = trackControl;
    if (pt != null) _videoPt = pt;
  }
}

class _RtspResponse {
  final int status;
  final String reason;
  final Map<String, String> headers;
  final String body;
  _RtspResponse({
    required this.status,
    required this.reason,
    required this.headers,
    required this.body,
  });
}
