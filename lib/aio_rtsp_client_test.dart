import 'dart:async';
import 'dart:convert';
import 'dart:io';

class RtspClient {
  static const String version = "RTSP/1.0";
  static const String userAgent = "Dart RTSP Client";
  static const String end = "\r\n";

  Socket? socket;
  int cseq = 0;
  String session = "";

  String host;
  int port;
  String uri;

  String buffer = "";

  RtspClient(String url)
      : host = _parse(url)["ip"],
        port = _parse(url)["port"],
        uri = _parse(url)["target"];

  static Map<String, dynamic> _parse(String url) {
    final r = RegExp(r"rtsp://(\d+\.\d+\.\d+\.\d+)(:(\d+))?(/.*)?");
    final m = r.firstMatch(url);

    if (m == null) {
      throw Exception("Invalid RTSP URL");
    }

    return {
      "ip": m.group(1)!,
      "port": m.group(3) != null ? int.parse(m.group(3)!) : 554,
      "target": m.group(4) ?? "/",
    };
  }

  Future<void> connect() async {
    socket = await Socket.connect(host, port);
    print("✅ Connected to rtsp://$host:$port$uri\n");
    _listen();
  }

  void _listen() {
    socket?.listen((data) {
      buffer += utf8.decode(data);

      while (buffer.contains("\r\n\r\n")) {
        final parts = buffer.split("\r\n\r\n");
        final msg = parts.first;
        buffer = parts.sublist(1).join("\r\n\r\n");

        _onResponse(msg);
      }
    });
  }

  void _send(String method, String url, Map<String, String> headers) {
    cseq++;
    headers["CSeq"] = "$cseq";
    headers["User-Agent"] = userAgent;

    if (session.isNotEmpty) {
      headers["Session"] = session;
    }

    final sb = StringBuffer();
    sb.write("$method $url $version$end");

    headers.forEach((k, v) => sb.write("$k: $v$end"));
    sb.write(end);

    print(">>>> RTSP REQUEST >>>>\n$sb");
    socket?.write(sb.toString());
  }

  void _onResponse(String msg) {
    print("<<<< RTSP RESPONSE <<<<\n$msg\n");

    final lines = msg.split("\r\n");
    final status = int.parse(lines.first.split(" ")[1]);

    final headers = <String, String>{};
    for (var line in lines.skip(1)) {
      if (line.contains(":")) {
        final p = line.split(":");
        headers[p[0].trim().toLowerCase()] = p.sublist(1).join(":").trim();
      }
    }

    final cseqHeader = headers["cseq"] ?? "0";
    final int respCseq = int.parse(cseqHeader);

    // Detect method by previous CSeq not needed because sequence is linear:
    if (respCseq == 1) {
      // RESPONSE TO OPTIONS
      describe();
    } else if (respCseq == 2) {
      // RESPONSE TO DESCRIBE
      setup();
    } else if (respCseq == 3) {
      // RESPONSE TO SETUP
      session = headers["session"] ?? "";
      play();
    } else if (respCseq == 4) {
      // RESPONSE TO PLAY
      print("🎬 Stream is playing...");
    }
  }

  // ====== CLIENT COMMANDS ======

  void options() =>
      _send("OPTIONS", uri, {});

  void describe() =>
      _send("DESCRIBE", uri, {"Accept": "application/sdp"});

  void setup() =>
      _send("SETUP", "$uri/trackID=1",
          {"Transport": "RTP/AVP/TCP;unicast;interleaved=0-1"});

  void play() =>
      _send("PLAY", uri, {"Range": "npt=0-"});

  void teardown() =>
      _send("TEARDOWN", uri, {});
}

void main() async {
  final client = RtspClient("rtsp://127.0.0.1/live.sdp");

  await client.connect();

  // Start handshake
  client.options();
}