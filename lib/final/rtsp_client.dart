// lib/rtsp/rtsp_client.dart
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'rtp_interleaved_parser.dart';
import 'h264_nalu_stream.dart';

class RtspClient {
  late final Socket _socket;

  final H264NaluStream naluOut = H264NaluStream();
  final _rtpParser = RtpInterleavedParser();

  String session = "";
  int _cseq = 0;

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
    final text = utf8.decode(data, allowMalformed: true);

    // RTP over TCP starts with "$"
    if (text.startsWith("\$")) {
      _rtpParser.pushBytes(data, (nalu) {
        naluOut.controller.add(nalu);
      });
      return;
    }

    _buffer += text;

    while (_buffer.contains("\r\n\r\n")) {
      final parts = _buffer.split("\r\n\r\n");
      final header = parts[0];
      _buffer = parts.sublist(1).join("\r\n\r\n");

      if (header.contains("200 OK") && header.contains("DESCRIBE")) {
        _send("SETUP", "/live.sdp/trackID=1",
            {"Transport": "RTP/AVP/TCP;interleaved=0-1"});
      }

      if (header.contains("200 OK") && header.contains("SETUP")) {
        final sessionLine = header
            .split("\r\n")
            .firstWhere((l) => l.startsWith("Session:"), orElse: () => "");
        session = sessionLine.replaceFirst("Session:", "").trim();

        _send("PLAY", "/live.sdp", {});
      }
    }
  }
}