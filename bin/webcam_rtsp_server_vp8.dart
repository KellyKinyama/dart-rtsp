// Serves the local webcam as VP8 over RTSP, encoded in pure Dart.
//
//   webcam ─ dart_usermedia ─ BGRX→I420 ─ media_codecs Vp8EncoderDart
//          ─ UserMediaVp8Camera ─ RtspServer (lib/rtsp_server.dart)
//
// Usage:
//   dart run bin/webcam_rtsp_server_vp8.dart [--bind 127.0.0.1] [--port 8554]
//       [--width 640] [--height 480] [--fps 30] [--bitrate 1000000]
//       [--speed -6]
//   -> rtsp://127.0.0.1:8554/live.sdp   (TCP-interleaved only)
//
// View it in a browser via WebRTC with:
//   dart run bin/rtsp_vp8_to_webrtc.dart rtsp://127.0.0.1:8554/live.sdp
//
// Needs dart-usermedia's native library built (capture only — no libvpx):
//   ..\dart-usermedia\native\scripts\build_native.ps1
// (or set USERMEDIA_FFI_PATH / pass --usermedia-lib).

import 'dart:async';
import 'dart:io';

import 'package:dart_rtsp/rtsp_server.dart';
import 'package:dart_rtsp/usermedia_vp8_source.dart';

Future<int> main(List<String> args) async {
  final opts = <String, String>{
    'bind': '127.0.0.1',
    'port': '8554',
    'width': '640',
    'height': '480',
    'fps': '30',
    'bitrate': '1000000',
    'speed': '-6',
    'usermedia-lib': '',
  };
  for (var i = 0; i < args.length; i++) {
    final a = args[i];
    final key = a.startsWith('--') ? a.substring(2) : null;
    if (a == '-h' ||
        a == '--help' ||
        key == null ||
        !opts.containsKey(key) ||
        i + 1 >= args.length) {
      stdout.writeln('Usage: webcam_rtsp_server_vp8 [--bind A] [--port N] '
          '[--width W] [--height H] [--fps F] [--bitrate BPS] '
          '[--speed <libvpx cpu_used, e.g. -6>] [--usermedia-lib PATH]');
      return a == '-h' || a == '--help' ? 0 : 64;
    }
    opts[key] = args[++i];
  }

  final camera = UserMediaVp8Camera(
    width: int.parse(opts['width']!),
    height: int.parse(opts['height']!),
    fps: int.parse(opts['fps']!),
    bitrate: int.parse(opts['bitrate']!),
    speed: int.parse(opts['speed']!),
    libraryPath: opts['usermedia-lib']!.isEmpty ? null : opts['usermedia-lib'],
  );
  final server = RtspServer(frameSourceFactory: camera.newSource);
  final bind = opts['bind']!;
  final port = int.parse(opts['port']!);
  await server.bind(InternetAddress(bind), port);
  stdout.writeln('[webcam] VP8 (pure Dart) — camera opens on first client');
  stdout.writeln('[webcam] try: rtsp://$bind:$port/live.sdp');

  final done = Completer<void>();
  ProcessSignal.sigint.watch().listen((_) async {
    if (done.isCompleted) return;
    stdout.writeln('\nShutting down...');
    await server.close();
    await camera.close();
    done.complete();
  });
  await done.future;
  return 0;
}
