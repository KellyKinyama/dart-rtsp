// bin/signaling_server.dart
import 'dart:io';
import 'dart:convert';
import 'gateway.dart';
import 'webrtc_publisher.dart';

void main() async {
  final publisher = WebRtcPublisher();
  final gateway = RtspToWebRtcGateway(publisher);

  await gateway.start("rtsp://127.0.0.1:554/live.sdp");

  final server = await HttpServer.bind('0.0.0.0', 8080);
  print("✅ Signaling WebSocket: ws://localhost:8080/ws");

  await for (HttpRequest req in server) {
    if (req.uri.path == '/ws') {
      final socket = await WebSocketTransformer.upgrade(req);

      socket.listen((msg) async {
        final jsonMsg = json.decode(msg);

        if (jsonMsg["type"] == "offer-request") {
          final sdp = await gateway.createOffer();
          socket.add(json.encode({"type": "offer", "sdp": sdp}));
        }

        if (jsonMsg["type"] == "answer") {
          await gateway.setAnswer(jsonMsg["sdp"]);
        }
      });
    }
  }
}
