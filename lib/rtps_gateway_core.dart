import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

class RtspToH264 {
  late Socket _socket;

  final _naluStream = StreamController<Uint8List>.broadcast();
  Stream<Uint8List> get nalus => _naluStream.stream;

  int _cseq = 0;
  String session = "";

  Future<void> connect(String url) async {
    final uri = Uri.parse(url);
    _socket = await Socket.connect(uri.host, uri.port);

    _socket.listen(_onData);

    _send("OPTIONS", uri.path, {});
    _send("DESCRIBE", uri.path, {"Accept": "application/sdp"});
  }

  void _send(String method, String path, Map<String, String> headers) {
    _cseq++;
    headers["CSeq"] = "$_cseq";
    headers["User-Agent"] = "Dart RTSP Gateway";

    if (session.isNotEmpty) {
      headers["Session"] = session;
    }

    final sb = StringBuffer("$method $path RTSP/1.0\r\n");
    headers.forEach((k, v) => sb.write("$k: $v\r\n"));
    sb.write("\r\n");

    _socket.write(sb.toString());
  }

  String _buffer = "";

  void _onData(Uint8List data) {
    _buffer += utf8.decode(data, allowMalformed: true);

    // RTP-over-TCP interleaving format:
    // $ <channel> <length_hi> <length_lo> <payload...>
    //
    if (_buffer.startsWith("\$")) {
      _parseInterleavedRtp();
      return;
    }

    if (_buffer.contains("\r\n\r\n")) {
      final parts = _buffer.split("\r\n\r\n");
      final header = parts.first;
      final body = parts.length > 1 ? parts[1] : "";
      _buffer = parts.skip(2).join("\r\n\r\n");

      if (header.contains("200 OK") && header.contains("DESCRIBE")) {
        // After DESCRIBE, do SETUP
        _send("SETUP", "/live.sdp/trackID=1",
            {"Transport": "RTP/AVP/TCP;unicast;interleaved=0-1"});
      }

      if (header.contains("200 OK") && header.contains("SETUP")) {
        session = _extractSession(header);
        _send("PLAY", "/live.sdp", {"Range": "npt=0-"});
      }
    }
  }

  String _extractSession(String header) {
    final line =
        header.split("\r\n").firstWhere((x) => x.startsWith("Session:"), orElse: () => "Session:0");
    return line.split(":")[1].trim();
  }

  /// Parse RTP over TCP interleaved frames ($)
  void _parseInterleavedRtp() {
    while (_buffer.startsWith("\$")) {
      if (_buffer.length < 4) return;

      final channel = _buffer.codeUnitAt(1);
      final len = (_buffer.codeUnitAt(2) << 8) | _buffer.codeUnitAt(3);

      if (_buffer.length < 4 + len) return;

      final payload = _buffer.substring(4, 4 + len);
      _buffer = _buffer.substring(4 + len);

      // Convert to bytes
      final bytes = Uint8List.fromList(payload.codeUnits);

      // Skip RTP header (12 bytes)
      final nalu = bytes.sublist(12);

      _naluStream.add(nalu);
    }
  }
}