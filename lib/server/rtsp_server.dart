import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'annexb_reader.dart';
import 'rtp_packetizer.dart';
import 'sdp_builder.dart';

/// A minimal but functional RTSP 1.0 server that streams a single
/// H.264 Annex-B file as one video track.
///
/// Supports:
///   - OPTIONS, DESCRIBE, SETUP, PLAY, PAUSE, TEARDOWN, GET_PARAMETER
///   - Transport: RTP/AVP/UDP (unicast) and RTP/AVP/TCP (interleaved)
///   - RFC 6184 H.264 single NAL and FU-A packetization
class RtspServer {
  final String videoFilePath;
  final InternetAddress address;
  final int port;
  final int frameRate;
  final String sessionName;
  final int payloadType;
  final int clockRate;

  late final Uint8List _sps;
  late final Uint8List _pps;
  late final List<_AccessUnit> _accessUnits;
  late final String _sdp;

  ServerSocket? _server;

  RtspServer({
    required this.videoFilePath,
    InternetAddress? address,
    this.port = 8554,
    this.frameRate = 25,
    this.sessionName = 'dart-rtsp stream',
    this.payloadType = 96,
    this.clockRate = 90000,
  }) : address = address ?? InternetAddress.anyIPv4;

  Future<void> start() async {
    _loadVideo();
    _server = await ServerSocket.bind(address, port);
    stdout.writeln(
      'RTSP server listening on rtsp://'
      '${address.address}:$port/stream',
    );
    _server!.listen(_handleClient);
  }

  Future<void> stop() async {
    await _server?.close();
    _server = null;
  }

  // ---------- video loading ----------

  void _loadVideo() {
    final file = File(videoFilePath);
    if (!file.existsSync()) {
      throw FileSystemException('Video file not found', videoFilePath);
    }
    final reader = AnnexBReader(file.readAsBytesSync());
    final nalus = reader.readAll();
    if (nalus.isEmpty) {
      throw StateError(
        'No NAL units found in $videoFilePath. '
        'File must be raw H.264 Annex-B.',
      );
    }

    Uint8List? sps;
    Uint8List? pps;
    for (final n in nalus) {
      final t = NaluType.of(n);
      if (t == NaluType.sps) sps = n;
      if (t == NaluType.pps) pps = n;
      if (sps != null && pps != null) break;
    }
    if (sps == null || pps == null) {
      throw StateError(
        'Stream missing SPS/PPS. Encode with global headers '
        '(e.g. ffmpeg -bsf:v h264_mp4toannexb or x264 with --repeat-headers).',
      );
    }
    _sps = sps;
    _pps = pps;

    _accessUnits = _groupAccessUnits(nalus);
    stdout.writeln(
      'Loaded ${_accessUnits.length} access units '
      '(${nalus.length} NALUs) from $videoFilePath',
    );

    _sdp = buildH264Sdp(
      sessionName: sessionName,
      payloadType: payloadType,
      clockRate: clockRate,
      sps: _sps,
      pps: _pps,
    );
  }

  /// Groups NALUs into access units (one displayable picture each).
  /// Boundary heuristic: a new VCL NALU after a previous VCL NALU starts a new AU.
  /// SPS/PPS/SEI/AUD attach to the next AU.
  List<_AccessUnit> _groupAccessUnits(List<Uint8List> nalus) {
    final units = <_AccessUnit>[];
    var pending = <Uint8List>[];
    var sawVcl = false;

    bool isVcl(int t) => t >= 1 && t <= 5;

    for (final n in nalus) {
      final t = NaluType.of(n);
      if (t == NaluType.aud) continue; // drop AUD
      if (isVcl(t)) {
        if (sawVcl) {
          units.add(_AccessUnit(pending));
          pending = <Uint8List>[];
          sawVcl = false;
        }
        pending.add(n);
        sawVcl = true;
      } else {
        pending.add(n);
      }
    }
    if (pending.isNotEmpty) units.add(_AccessUnit(pending));
    return units;
  }

  // ---------- client handling ----------

  void _handleClient(Socket client) {
    final session = _RtspSession(socket: client, server: this);
    session.start();
  }
}

class _AccessUnit {
  final List<Uint8List> nalus;
  _AccessUnit(this.nalus);
}

/// Per-connection RTSP session.
class _RtspSession {
  final Socket socket;
  final RtspServer server;

  static final _rng = Random();
  final String sessionId = _rng
      .nextInt(0x7FFFFFFF)
      .toRadixString(16)
      .padLeft(8, '0');

  final List<int> _rxBuffer = <int>[];

  _Transport? transport;
  RawDatagramSocket? _rtpUdp;
  RawDatagramSocket? _rtcpUdp;
  RtpH264Packetizer? _packetizer;
  Timer? _streamTimer;
  bool _playing = false;
  int _auIndex = 0;
  final int _baseTimestamp = _rng.nextInt(0x7FFFFFFF);

  _RtspSession({required this.socket, required this.server});

  void start() {
    final peer = '${socket.remoteAddress.address}:${socket.remotePort}';
    stdout.writeln('[$sessionId] client connected from $peer');
    socket.listen(
      _onData,
      onError: (e, _) => _close('error: $e'),
      onDone: () => _close('disconnected'),
      cancelOnError: true,
    );
  }

  void _onData(List<int> chunk) {
    _rxBuffer.addAll(chunk);
    while (true) {
      final msg = _tryParseMessage();
      if (msg == null) break;
      _handleRequest(msg);
    }
  }

  /// Parses the next complete RTSP request from the rx buffer.
  /// Skips any interleaved binary frames the client may send.
  _RtspRequest? _tryParseMessage() {
    // Skip leading interleaved frames ($ <ch> <len:16> <data>).
    while (_rxBuffer.isNotEmpty && _rxBuffer[0] == 0x24) {
      if (_rxBuffer.length < 4) return null;
      final len = (_rxBuffer[2] << 8) | _rxBuffer[3];
      if (_rxBuffer.length < 4 + len) return null;
      _rxBuffer.removeRange(0, 4 + len);
    }
    if (_rxBuffer.isEmpty) return null;

    // Find header end \r\n\r\n.
    var headerEnd = -1;
    for (var i = 0; i + 3 < _rxBuffer.length; i++) {
      if (_rxBuffer[i] == 0x0D &&
          _rxBuffer[i + 1] == 0x0A &&
          _rxBuffer[i + 2] == 0x0D &&
          _rxBuffer[i + 3] == 0x0A) {
        headerEnd = i + 4;
        break;
      }
    }
    if (headerEnd < 0) return null;

    final headerBytes = _rxBuffer.sublist(0, headerEnd);
    final headerText = ascii.decode(headerBytes, allowInvalid: true);
    final lines = headerText.split('\r\n');
    final requestLine = lines.first.split(' ');
    if (requestLine.length < 3) {
      _rxBuffer.removeRange(0, headerEnd);
      return null;
    }
    final headers = <String, String>{};
    for (var i = 1; i < lines.length; i++) {
      final line = lines[i];
      if (line.isEmpty) continue;
      final colon = line.indexOf(':');
      if (colon <= 0) continue;
      headers[line.substring(0, colon).trim().toLowerCase()] = line
          .substring(colon + 1)
          .trim();
    }
    final contentLength = int.tryParse(headers['content-length'] ?? '0') ?? 0;
    if (_rxBuffer.length < headerEnd + contentLength) return null;

    final body = contentLength > 0
        ? Uint8List.fromList(
            _rxBuffer.sublist(headerEnd, headerEnd + contentLength),
          )
        : Uint8List(0);
    _rxBuffer.removeRange(0, headerEnd + contentLength);

    return _RtspRequest(
      method: requestLine[0],
      uri: requestLine[1],
      version: requestLine[2],
      headers: headers,
      body: body,
    );
  }

  void _handleRequest(_RtspRequest req) {
    stdout.writeln('[$sessionId] >> ${req.method} ${req.uri}');
    final cseq = req.headers['cseq'] ?? '0';
    switch (req.method.toUpperCase()) {
      case 'OPTIONS':
        _send(
          _response(
            200,
            'OK',
            cseq,
            headers: {
              'Public':
                  'OPTIONS, DESCRIBE, SETUP, TEARDOWN, '
                  'PLAY, PAUSE, GET_PARAMETER',
            },
          ),
        );
        break;
      case 'DESCRIBE':
        final sdpBytes = utf8.encode(server._sdp);
        _send(
          _response(
            200,
            'OK',
            cseq,
            headers: {
              'Content-Base': '${req.uri}/',
              'Content-Type': 'application/sdp',
              'Content-Length': sdpBytes.length.toString(),
            },
            body: sdpBytes,
          ),
        );
        break;
      case 'SETUP':
        // ignore: discarded_futures
        _handleSetup(req, cseq);
        break;
      case 'PLAY':
        _handlePlay(req, cseq);
        break;
      case 'PAUSE':
        _streamTimer?.cancel();
        _streamTimer = null;
        _playing = false;
        _send(_response(200, 'OK', cseq, headers: {'Session': sessionId}));
        break;
      case 'GET_PARAMETER':
        _send(_response(200, 'OK', cseq, headers: {'Session': sessionId}));
        break;
      case 'TEARDOWN':
        _send(_response(200, 'OK', cseq, headers: {'Session': sessionId}));
        _close('teardown');
        break;
      default:
        _send(_response(405, 'Method Not Allowed', cseq));
    }
  }

  Future<void> _handleSetup(_RtspRequest req, String cseq) async {
    final transportHeader = req.headers['transport'];
    if (transportHeader == null) {
      _send(_response(400, 'Bad Request', cseq));
      return;
    }
    final parsed = _Transport.parse(transportHeader);
    if (parsed == null) {
      _send(_response(461, 'Unsupported Transport', cseq));
      return;
    }
    transport = parsed;

    final headers = <String, String>{'Session': '$sessionId;timeout=60'};

    if (parsed.isTcp) {
      headers['Transport'] =
          'RTP/AVP/TCP;unicast;interleaved=${parsed.rtpChannel}-${parsed.rtcpChannel}';
    } else {
      final pair = await _bindUdpPair();
      if (pair == null) {
        _send(_response(500, 'Internal Server Error', cseq));
        return;
      }
      _rtpUdp = pair.rtp;
      _rtcpUdp = pair.rtcp;
      _rtcpUdp?.listen((_) => _rtcpUdp?.receive());
      headers['Transport'] =
          'RTP/AVP;unicast;'
          'client_port=${parsed.clientRtpPort}-${parsed.clientRtcpPort};'
          'server_port=${pair.rtpPort}-${pair.rtcpPort};'
          'ssrc=${_ssrc().toRadixString(16).padLeft(8, '0')}';
    }
    _send(_response(200, 'OK', cseq, headers: headers));
  }

  int? _ssrcCache;
  int _ssrc() => _ssrcCache ??= _RtspSession._rng.nextInt(0x7FFFFFFF);

  Future<_UdpPair?> _bindUdpPair() async {
    for (var p = 50000; p < 60000; p += 2) {
      try {
        final rtp = await RawDatagramSocket.bind(InternetAddress.anyIPv4, p);
        try {
          final rtcp = await RawDatagramSocket.bind(
            InternetAddress.anyIPv4,
            p + 1,
          );
          return _UdpPair(rtp, rtcp, p, p + 1);
        } catch (_) {
          rtp.close();
        }
      } catch (_) {
        /* try next */
      }
    }
    return null;
  }

  void _handlePlay(_RtspRequest req, String cseq) {
    if (transport == null) {
      _send(_response(455, 'Method Not Valid in This State', cseq));
      return;
    }
    _packetizer = RtpH264Packetizer(
      payloadType: server.payloadType,
      ssrc: _ssrc(),
      initialSequenceNumber: _RtspSession._rng.nextInt(0xFFFF),
    );
    _auIndex = 0;
    _playing = true;

    _send(
      _response(
        200,
        'OK',
        cseq,
        headers: {
          'Session': sessionId,
          'Range': 'npt=0.000-',
          'RTP-Info': '${req.uri};seq=0;rtptime=$_baseTimestamp',
        },
      ),
    );
    _scheduleStream();
  }

  void _scheduleStream() {
    final periodUs = (1000000 / server.frameRate).round();
    _streamTimer?.cancel();
    _streamTimer = Timer.periodic(Duration(microseconds: periodUs), (_) {
      if (!_playing) return;
      _sendNextAccessUnit();
    });
  }

  void _sendNextAccessUnit() {
    if (server._accessUnits.isEmpty) return;
    final au = server._accessUnits[_auIndex % server._accessUnits.length];
    final ts =
        (_baseTimestamp + ((_auIndex * server.clockRate) ~/ server.frameRate)) &
        0xFFFFFFFF;
    _auIndex++;

    // For each NALU in the access unit, marker bit on the very last packet.
    for (var i = 0; i < au.nalus.length; i++) {
      final isLastNalu = i == au.nalus.length - 1;
      final pkts = _packetizer!.packetize(
        nalu: au.nalus[i],
        rtpTimestamp: ts,
        marker: isLastNalu,
      );
      for (final pkt in pkts) {
        _sendRtp(pkt);
      }
    }
  }

  void _sendRtp(Uint8List packet) {
    final t = transport;
    if (t == null) return;
    if (t.isTcp) {
      // $ <channel> <length:16> <packet>
      final hdr = Uint8List(4);
      hdr[0] = 0x24;
      hdr[1] = t.rtpChannel;
      hdr[2] = (packet.length >> 8) & 0xFF;
      hdr[3] = packet.length & 0xFF;
      try {
        socket.add(hdr);
        socket.add(packet);
      } catch (_) {
        /* ignore */
      }
    } else {
      _rtpUdp?.send(packet, socket.remoteAddress, t.clientRtpPort);
    }
  }

  void _send(String response) {
    stdout.writeln('[$sessionId] << ${response.split('\r\n').first}');
    socket.add(utf8.encode(response));
  }

  String _response(
    int code,
    String reason,
    String cseq, {
    Map<String, String>? headers,
    List<int>? body,
  }) {
    final sb = StringBuffer()
      ..write('RTSP/1.0 $code $reason\r\n')
      ..write('CSeq: $cseq\r\n')
      ..write('Server: dart-rtsp/1.0\r\n')
      ..write('Date: ${HttpDate.format(DateTime.now().toUtc())}\r\n');
    headers?.forEach((k, v) => sb.write('$k: $v\r\n'));
    sb.write('\r\n');
    if (body != null) sb.write(utf8.decode(body, allowMalformed: true));
    return sb.toString();
  }

  void _close(String reason) {
    if (_streamTimer != null) {
      _streamTimer!.cancel();
      _streamTimer = null;
    }
    _rtpUdp?.close();
    _rtcpUdp?.close();
    _rtpUdp = null;
    _rtcpUdp = null;
    try {
      socket.destroy();
    } catch (_) {}
    stdout.writeln('[$sessionId] closed: $reason');
  }
}

class _RtspRequest {
  final String method;
  final String uri;
  final String version;
  final Map<String, String> headers;
  final Uint8List body;
  _RtspRequest({
    required this.method,
    required this.uri,
    required this.version,
    required this.headers,
    required this.body,
  });
}

class _Transport {
  final bool isTcp;
  final int rtpChannel;
  final int rtcpChannel;
  final int clientRtpPort;
  final int clientRtcpPort;

  _Transport({
    required this.isTcp,
    this.rtpChannel = 0,
    this.rtcpChannel = 1,
    this.clientRtpPort = 0,
    this.clientRtcpPort = 0,
  });

  static _Transport? parse(String header) {
    final parts = header.split(',').first.split(';');
    final spec = parts.first.trim().toUpperCase();
    final params = <String, String>{};
    for (var i = 1; i < parts.length; i++) {
      final p = parts[i].trim();
      final eq = p.indexOf('=');
      if (eq < 0) {
        params[p.toLowerCase()] = '';
      } else {
        params[p.substring(0, eq).toLowerCase()] = p.substring(eq + 1);
      }
    }
    if (spec.startsWith('RTP/AVP/TCP') || params.containsKey('interleaved')) {
      final inter = (params['interleaved'] ?? '0-1').split('-');
      return _Transport(
        isTcp: true,
        rtpChannel: int.tryParse(inter[0]) ?? 0,
        rtcpChannel: inter.length > 1 ? int.tryParse(inter[1]) ?? 1 : 1,
      );
    }
    if (spec.startsWith('RTP/AVP') || spec.startsWith('RTP/AVP/UDP')) {
      final ports = (params['client_port'] ?? '0-0').split('-');
      return _Transport(
        isTcp: false,
        clientRtpPort: int.tryParse(ports[0]) ?? 0,
        clientRtcpPort: ports.length > 1 ? int.tryParse(ports[1]) ?? 0 : 0,
      );
    }
    return null;
  }
}

class _UdpPair {
  final RawDatagramSocket rtp;
  final RawDatagramSocket rtcp;
  final int rtpPort;
  final int rtcpPort;
  _UdpPair(this.rtp, this.rtcp, this.rtpPort, this.rtcpPort);
}
