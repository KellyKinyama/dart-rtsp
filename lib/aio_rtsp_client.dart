import 'dart:async';
import 'dart:convert';
import 'dart:io';

class RtspClient {
  static const String rtspVersion = "RTSP/1.0";
  static const String userAgent = "Dart Rtsp Client 1.0";
  static const String lineEnding = "\r\n";

  Socket? _socket;
  late String _serverIp;
  late int _serverPort;
  late String _target;
  late String _url;

  int _cseq = 0;
  String _sessionId = "";
  bool running = false;
  bool playing = false;

  Map<int, String> _cseqMap = {};
  String _buffer = "";

  RtspClient(String url) {
    _url = url;
    final data = _parseUrl(url);

    _serverIp = data['ip'];
    _serverPort = data['port'];
    _target = data['target'];

    _connect();
    running = true;
    _listenLoop();
  }

  // -------------------------------
  // URL parsing
  // -------------------------------
  Map<String, dynamic> _parseUrl(String url) {
    final regex = RegExp(r"rtsp://(\d+\.\d+\.\d+\.\d+)(:(\d+))?(/.*)?");
    final match = regex.firstMatch(url);

    if (match == null) {
      throw Exception("Invalid RTSP URL");
    }

    return {
      "ip": match.group(1)!,
      "port": match.group(3) != null ? int.parse(match.group(3)!) : 554,
      "target": match.group(4) ?? "",
    };
  }

  // -------------------------------
  // TCP Connection
  // -------------------------------
  Future<void> _connect() async {
    _socket = await Socket.connect(_serverIp, _serverPort);
    print("Connected to RTSP server $_serverIp:$_serverPort");
  }

  // -------------------------------
  // Listen for responses
  // -------------------------------
  void _listenLoop() {
    _socket?.listen((data) {
      _buffer += utf8.decode(data);

      // Check for full RTSP message
      while (_buffer.contains("\r\n\r\n")) {
        final parts = _buffer.split("\r\n\r\n");
        final msg = parts.first;
        final rest = parts.sublist(1).join("\r\n\r\n");
        _buffer = rest;

        _processResponse(msg);
      }
    });
  }

  // -------------------------------
  // Send RTSP message
  // -------------------------------
  void _send(String method, String url, Map<String, dynamic> headers) {
    _cseq++;
    _cseqMap[_cseq] = method;

    final buffer = StringBuffer();
    buffer.write("$method $url $rtspVersion$lineEnding");

    headers["CSeq"] = _cseq;
    headers["User-Agent"] = userAgent;

    if (_sessionId.isNotEmpty) {
      headers["Session"] = _sessionId;
    }

    headers.forEach((k, v) {
      buffer.write("$k: $v$lineEnding");
    });

    buffer.write(lineEnding);

    print(">>>>> RTSP REQUEST >>>>>");
    print(buffer.toString());

    _socket?.write(buffer.toString());
  }

  // -------------------------------
  // Response Processing
  // -------------------------------
  void _processResponse(String msg) {
    print("<<<<< RTSP RESPONSE <<<<<");
    print(msg);

    final lines = msg.split("\r\n");
    final statusLine = lines.first.split(" ");
    final statusCode = int.parse(statusLine[1]);

    final headers = <String, String>{};
    for (var line in lines.skip(1)) {
      if (line.contains(":")) {
        final parts = line.split(":");
        headers[parts[0].trim().toLowerCase()] = parts
            .sublist(1)
            .join(":")
            .trim();
      }
    }

    final cseq = int.parse(headers["cseq"] ?? "0");
    final method = _cseqMap[cseq];

    if (method == "DESCRIBE") {
      doSetup();
    } else if (method == "SETUP") {
      _sessionId = headers["session"] ?? "";
      doPlay();
      _startHeartbeat();
    } else if (method == "PLAY") {
      playing = true;
    } else if (method == "TEARDOWN") {
      running = false;
    }
  }

  // -------------------------------
  // RTSP Commands
  // -------------------------------
  void doDescribe() {
    _send("DESCRIBE", _url, {"Accept": "application/sdp"});
  }

  void doSetup() {
    _send("SETUP", "$_url/trackID=1", {
      "Transport": "RTP/AVP/TCP;unicast;interleaved=0-1",
    });
  }

  void doPlay() {
    _send("PLAY", _url, {"Range": "npt=0-"});
  }

  void doPause() {
    _send("PAUSE", _url, {});
  }

  void doTeardown() {
    _send("TEARDOWN", _url, {});
  }

  void doGetParameter() {
    _send("GET_PARAMETER", _url, {});
  }

  // -------------------------------
  // Heartbeat (GET_PARAMETER every 10s)
  // -------------------------------
  void _startHeartbeat() {
    Timer.periodic(Duration(seconds: 10), (t) {
      if (!running) {
        t.cancel();
      } else {
        doGetParameter();
      }
    });
  }
}

void main() {
  final client = RtspClient("rtsp://192.168.1.10:554/live.sdp");
  client.doDescribe();
}
