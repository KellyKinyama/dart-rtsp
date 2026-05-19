// dart_rtsp — tiny RTSP verifier. OPTIONS/DESCRIBE/SETUP/PLAY over TCP-
// interleaved, then count RTP packets, frames (marker bit), and bytes for
// a few seconds. No video decoding — just proves the pipe carries data.
//
// Usage:
//   dart run bin/rtsp_check.dart                                   # default
//   dart run bin/rtsp_check.dart rtsp://127.0.0.1:8555/live.sdp
//   dart run bin/rtsp_check.dart rtsp://127.0.0.1:8555/live.sdp 10  # 10 s

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

Future<int> main(List<String> args) async {
  final url = args.isNotEmpty ? args[0] : 'rtsp://127.0.0.1:8555/live.sdp';
  final seconds = args.length > 1 ? int.parse(args[1]) : 5;
  final uri = Uri.parse(url);
  if (uri.scheme != 'rtsp') {
    stderr.writeln('expected rtsp:// url');
    return 64;
  }

  final socket = await Socket.connect(uri.host, uri.port);
  stdout.writeln('connected to ${uri.host}:${uri.port}');

  final buf = BytesBuilder(copy: false);
  var cseq = 0;
  String? session;
  var packets = 0;
  var frames = 0;
  var bytes = 0;
  final done = Completer<void>();

  Future<Map<String, String>> request(
    String method,
    String target, [
    Map<String, String> extra = const {},
  ]) async {
    cseq++;
    final hdrs = <String, String>{
      'CSeq': '$cseq',
      'User-Agent': 'rtsp_check/0.1',
      ...extra,
    };
    if (session != null) hdrs['Session'] = session!;
    final sb = StringBuffer('$method $target RTSP/1.0\r\n');
    hdrs.forEach((k, v) => sb.write('$k: $v\r\n'));
    sb.write('\r\n');
    socket.write(sb.toString());

    while (true) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
      final b = buf.toBytes();
      final idx = _findCrlfCrlf(b);
      if (idx < 0) continue;
      final headerText = utf8.decode(
        Uint8List.sublistView(b, 0, idx),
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
      if (b.length < idx + 4 + cl) continue;
      final body = cl == 0
          ? ''
          : utf8.decode(
              Uint8List.sublistView(b, idx + 4, idx + 4 + cl),
              allowMalformed: true,
            );
      buf
        ..clear()
        ..add(Uint8List.sublistView(b, idx + 4 + cl));
      stdout.writeln('<- ${lines.first}');
      if (body.isNotEmpty) stdout.writeln(body.trim());
      return {...headers, '_status': lines.first, '_body': body};
    }
  }

  var playStarted = false;

  socket.listen(
    (data) {
      if (!playStarted) {
        buf.add(data);
        return;
      }
      // After PLAY: drain interleaved $<ch><len><rtp> frames.
      buf.add(data);
      while (true) {
        final b = buf.toBytes();
        if (b.isEmpty) {
          buf.clear();
          break;
        }
        if (b[0] != 0x24) {
          // Stray RTSP response (e.g. keepalive). Skip up to next $.
          final i = b.indexOf(0x24);
          if (i < 0) {
            buf.clear();
            break;
          }
          buf
            ..clear()
            ..add(Uint8List.sublistView(b, i));
          continue;
        }
        if (b.length < 4) {
          buf
            ..clear()
            ..add(b);
          break;
        }
        final len = (b[2] << 8) | b[3];
        if (b.length < 4 + len) {
          buf
            ..clear()
            ..add(b);
          break;
        }
        final rtp = Uint8List.sublistView(b, 4, 4 + len);
        packets++;
        bytes += rtp.length;
        if (rtp.length >= 2 && (rtp[1] & 0x80) != 0) frames++;
        buf
          ..clear()
          ..add(Uint8List.sublistView(b, 4 + len));
      }
    },
    onDone: () {
      if (!done.isCompleted) done.complete();
    },
    onError: (Object e) {
      stderr.writeln('socket: $e');
      if (!done.isCompleted) done.complete();
    },
  );

  await request('OPTIONS', url);
  final desc = await request('DESCRIBE', url, {'Accept': 'application/sdp'});
  final base = desc['content-base'] ?? (url.endsWith('/') ? url : '$url/');
  final trackUrl = '${base}trackID=1';
  final setup = await request('SETUP', trackUrl, {
    'Transport': 'RTP/AVP/TCP;unicast;interleaved=0-1',
  });
  session = setup['session']?.split(';').first.trim();
  playStarted = true;
  await request('PLAY', url, {'Range': 'npt=0.000-'});

  stdout.writeln('--- counting RTP for $seconds s ---');
  Timer.periodic(const Duration(seconds: 1), (t) {
    if (t.tick > seconds) {
      t.cancel();
      socket.destroy();
      if (!done.isCompleted) done.complete();
      return;
    }
    stdout.writeln(
      '  t=${t.tick}s  pkts=$packets  frames=$frames  bytes=$bytes',
    );
  });

  await done.future;
  stdout.writeln(
    '=== TOTAL: $packets RTP pkts, $frames frames, $bytes bytes '
    'in $seconds s ===',
  );
  if (packets == 0) {
    stderr.writeln('FAIL: no RTP received');
    return 1;
  }
  stdout.writeln('OK');
  return 0;
}

int _findCrlfCrlf(Uint8List b) {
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
