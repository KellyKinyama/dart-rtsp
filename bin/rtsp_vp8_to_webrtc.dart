// rtsp_vp8_to_webrtc — pull VP8 from an RTSP server (such as
// bin/rtsp_server_vp8.dart) and fan it out to browser viewers via WebRTC
// with the VP8 frames passed through unchanged.
//
// Usage:
//   dart run bin/rtsp_vp8_to_webrtc.dart \
//       --ip 127.0.0.1 --http-port 8080 \
//       rtsp://127.0.0.1:8555/live.sdp
//
// Then open http://127.0.0.1:8080/ and click "Watch".

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:dart_rtsp/vp8_rtsp_client.dart';
import 'package:pure_dart_webrtc/signal/sdp_v2.dart' as sdpv2;
import 'package:pure_dart_webrtc/src/codecs/vpx/vp8_rtp_payloader.dart';
import 'package:pure_dart_webrtc/webrtc/webrtc.dart';

Future<Never> main(List<String> args) async {
  var ip = '127.0.0.1';
  var httpPort = 8080;
  var rtpBase = 50000;
  String? rtspUrl;
  for (var i = 0; i < args.length; i++) {
    final a = args[i];
    switch (a) {
      case '--ip':
        ip = args[++i];
        break;
      case '--http-port':
        httpPort = int.parse(args[++i]);
        break;
      case '--rtp-port':
        rtpBase = int.parse(args[++i]);
        break;
      case '-h':
      case '--help':
        stdout.writeln(
          'Usage: rtsp_vp8_to_webrtc [--ip ADDR] [--http-port N] [--rtp-port N] <rtsp-url>',
        );
        exit(0);
      default:
        rtspUrl = a;
    }
  }
  if (rtspUrl == null) {
    stderr.writeln('Missing RTSP URL.');
    stderr.writeln('Try: rtsp://127.0.0.1:8555/live.sdp');
    exit(64);
  }

  final hub = Vp8Hub(name: 'cam');
  final client = RtspVp8Client(url: rtspUrl, hub: hub, logTag: 'rtsp');
  unawaited(client.runForever());

  unawaited(_runHttpServer(InternetAddress(ip), httpPort, rtpBase, hub));
  stdout.writeln('[main] viewer: http://$ip:$httpPort/');
  await Completer<Never>().future;
}

int _nextWebrtcPortOffset = 0;

Future<void> _runHttpServer(
  InternetAddress ip,
  int port,
  int rtpBasePort,
  Vp8Hub hub,
) async {
  final server = await HttpServer.bind(ip, port);
  await for (final req in server) {
    if (req.uri.path == '/' || req.uri.path == '/index.html') {
      req.response.headers.contentType = ContentType(
        'text',
        'html',
        charset: 'utf-8',
      );
      req.response.write(_demoHtml);
      await req.response.close();
      continue;
    }
    if (req.uri.path == '/ws') {
      try {
        final ws = await WebSocketTransformer.upgrade(req);
        unawaited(_handleViewer(ws, ip, rtpBasePort, hub));
      } catch (e) {
        stderr.writeln('[webrtc] WS upgrade failed: $e');
      }
      continue;
    }
    req.response.statusCode = HttpStatus.notFound;
    await req.response.close();
  }
}

Future<void> _handleViewer(
  WebSocket ws,
  InternetAddress ip,
  int basePort,
  Vp8Hub hub,
) async {
  final port = basePort + _nextWebrtcPortOffset++;
  final pc = RTCPeerConnection(
    RTCConfiguration(defaultVideoCodecs: [Vp8Codec()]),
  );
  final tx = pc.addTransceiver(
    trackOrKind: MediaKind.video,
    direction: RTCRtpTransceiverDirection.sendonly,
  );
  await pc.bind(ip, port, announceAddress: ip);
  stdout.writeln('[webrtc] new viewer on UDP $port (VP8 passthrough)');

  final ssrc = Random.secure().nextInt(0xFFFFFFFE) + 1;

  pc.onIceCandidate = (cand) {
    if (cand == null) {
      ws.add(jsonEncode({'type': 'candidate', 'candidate': null}));
      return;
    }
    ws.add(
      jsonEncode({
        'type': 'candidate',
        'candidate': cand.candidate,
        'sdpMid': cand.sdpMid,
        'sdpMLineIndex': cand.sdpMLineIndex,
      }),
    );
  };

  final offer = await pc.createOffer();
  final offerSdp = _addSendOnlySsrc(offer.sdp, ssrc, streamId: 'cam');
  await pc.setLocalDescription(
    RTCSessionDescription(RTCSdpType.offer, offerSdp),
  );
  ws.add(jsonEncode({'type': 'offer', 'sdp': offerSdp}));

  StreamSubscription<Vp8Frame>? sub;
  var seq = Random.secure().nextInt(0x10000);
  var framesSent = 0;
  var keyframesSent = 0;
  var bytesSent = 0;

  pc.onConnectionStateChange = (state) {
    if (state == RTCPeerConnectionState.connected && sub == null) {
      stdout.writeln('[webrtc] DTLS connected on $port — subscribing');
      var pt = 96;
      for (final c in tx.codecs) {
        if (c is Vp8Codec) {
          pt = c.payloadType;
          break;
        }
      }
      var sendChain = Future<void>.value();
      sub = hub.subscribe().listen((f) {
        final pkts = packetizeVp8Frame(
          frame: f.data,
          ssrc: ssrc,
          timestamp: f.timestamp90khz,
          startSeq: seq,
          payloadType: pt,
        );
        seq = (seq + pkts.length) & 0xffff;
        // Chain sends so packets reach SRTP in sequence order; interleaved
        // frames make the SRTP sender think seq wrapped and bump its ROC,
        // after which the browser rejects every packet.
        sendChain = sendChain.then((_) async {
          try {
            for (final p in pkts) {
              await tx.sender.send(p.rawData);
            }
          } catch (e) {
            stderr.writeln('[webrtc] send on $port failed: $e');
          }
        });
        framesSent++;
        bytesSent += f.data.length;
        if (f.isKeyframe) keyframesSent++;
      });
      Timer.periodic(const Duration(seconds: 2), (t) {
        if (sub == null) {
          t.cancel();
          return;
        }
        stdout.writeln(
          '[webrtc] port=$port pt=$pt ssrc=$ssrc '
          'frames=$framesSent kf=$keyframesSent bytes=$bytesSent',
        );
      });
    } else if (state == RTCPeerConnectionState.failed ||
        state == RTCPeerConnectionState.closed ||
        state == RTCPeerConnectionState.disconnected) {
      sub?.cancel();
      sub = null;
    }
  };

  // Process signalling messages strictly in order: browser ICE candidates
  // can arrive while setRemoteDescription(answer) is still in flight.
  var pending = Future<void>.value();
  Future<void> handle(Object? raw) async {
    try {
      final msg = jsonDecode(raw as String) as Map<String, dynamic>;
      switch (msg['type']) {
        case 'answer':
          await pc.setRemoteDescription(
            RTCSessionDescription(RTCSdpType.answer, msg['sdp'] as String),
          );
          break;
        case 'candidate':
          final cand = msg['candidate'];
          if (cand == null) break;
          await pc.addIceCandidate(
            RTCIceCandidate(
              candidate: cand as String,
              sdpMid: msg['sdpMid'] as String?,
              sdpMLineIndex: msg['sdpMLineIndex'] as int?,
            ),
          );
          break;
      }
    } catch (e, st) {
      stderr.writeln('[webrtc] WS error: $e\n$st');
    }
  }

  ws.listen(
    (raw) => pending = pending.then((_) => handle(raw)),
    onDone: () async {
      sub?.cancel();
      pc.close();
      stdout.writeln('[webrtc] viewer on $port disconnected');
    },
    cancelOnError: true,
  );
}

String _addSendOnlySsrc(String sdp, int ssrc, {required String streamId}) {
  final session = sdpv2.parseSdp(sdp);
  for (final m in session.mediaList) {
    if ((m['type'] as String?) != 'video') continue;
    final ssrcs = (m['ssrcs'] as List?) ?? <Map<String, dynamic>>[];
    final cname = 'rtsp-vp8-$streamId';
    final track = '$streamId-video';
    ssrcs.add({'id': ssrc, 'attribute': 'cname', 'value': cname});
    ssrcs.add({'id': ssrc, 'attribute': 'msid', 'value': '$streamId $track'});
    m['ssrcs'] = ssrcs;
    break;
  }
  return sdpv2.writeSdp(session);
}

const _demoHtml = r'''
<!doctype html>
<html><head><meta charset="utf-8"><title>rtsp_vp8_to_webrtc</title>
<style>
  body{font:14px sans-serif;margin:1em;background:#111;color:#eee}
  video{width:640px;background:#000;border:1px solid #444}
  #log{font-family:monospace;white-space:pre-wrap;background:#000;
       padding:.5em;height:8em;overflow:auto;margin-top:.5em}
</style></head><body>
<h2>rtsp_vp8_to_webrtc</h2>
<button id="go">Watch</button>
<div><video id="v" autoplay playsinline muted></video></div>
<div id="log"></div>
<script>
const log = (...a) => {
  document.getElementById('log').textContent += a.join(' ') + '\n';
};
document.getElementById('go').onclick = async () => {
  const ws = new WebSocket(`ws://${location.host}/ws`);
  await new Promise(r => ws.onopen = r);
  const pc = new RTCPeerConnection();
  const pendingCands = [];
  let remoteReady = false;
  pc.addTransceiver('video', {direction:'recvonly'});
  pc.ontrack = (e) => {
    setInterval(async () => {
      const s = await pc.getStats();
      let r = null;
      s.forEach(v => { if (v.type === 'inbound-rtp' && v.kind === 'video') r = v; });
      if (r) log('inbound', 'pkts=' + r.packetsReceived,
                          'bytes=' + r.bytesReceived,
                          'frames=' + (r.framesDecoded||0),
                          'lost=' + (r.packetsLost||0));
    }, 2000);
    document.getElementById('v').srcObject = e.streams[0] ||
        new MediaStream([e.track]);
    log('ontrack', e.track.kind);
  };
  pc.oniceconnectionstatechange = () => log('ice:', pc.iceConnectionState);
  pc.onicecandidate = (e) => {
    if (!e.candidate) return ws.send(JSON.stringify(
      {type:'candidate', candidate:null}));
    ws.send(JSON.stringify({
      type:'candidate', candidate:e.candidate.candidate,
      sdpMid:e.candidate.sdpMid, sdpMLineIndex:e.candidate.sdpMLineIndex,
    }));
  };
  ws.onmessage = async (ev) => {
    const m = JSON.parse(ev.data);
    if (m.type === 'offer') {
      await pc.setRemoteDescription({type:'offer', sdp:m.sdp});
      const ans = await pc.createAnswer();
      await pc.setLocalDescription(ans);
      ws.send(JSON.stringify({type:'answer', sdp:ans.sdp}));
      log('sent answer');
      for (const c of pendingCands) {
        try { await pc.addIceCandidate(c); } catch (e) { log('ice err:', e); }
      }
      pendingCands.length = 0;
      remoteReady = true;
    } else if (m.type === 'candidate' && m.candidate) {
      if (!remoteReady) { pendingCands.push(m); return; }
      try { await pc.addIceCandidate(m); } catch (e) { log('ice err:', e); }
    }
  };
};
</script></body></html>
''';
