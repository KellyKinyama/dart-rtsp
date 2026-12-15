// Serves the local webcam as H.264 over RTSP (Windows).
//
//   webcam ─ dart_usermedia (Media Foundation) ─ MF H.264 encoder (Baseline)
//          ─ UserMediaH264Source ─ RtspServer (lib/server)
//
// Usage:
//   dart run bin/webcam_rtsp_server.dart [--port 8554] [--address 0.0.0.0]
//       [--width 1280] [--height 720] [--fps 30] [--bitrate 2000000]
//   -> rtsp://127.0.0.1:8554/webcam   (any path is accepted)
//
// Needs dart-usermedia's native library built:
//   ..\dart-usermedia\native\scripts\build_native.ps1
// (or set USERMEDIA_FFI_PATH / pass --usermedia-lib).

import 'dart:async';
import 'dart:io';

import 'package:dart_rtsp/server/rtsp_server.dart';
import 'package:dart_rtsp/server/usermedia_h264_source.dart';

Future<int> main(List<String> args) async {
  final opts = _parse(args, const {
    'address': '0.0.0.0',
    'port': '8554',
    'width': '1280',
    'height': '720',
    'fps': '30',
    'bitrate': '2000000',
    'usermedia-lib': '',
  });
  if (opts == null) {
    stdout.writeln('Usage: webcam_rtsp_server [--address A] [--port N] '
        '[--width W] [--height H] [--fps F] [--bitrate BPS] '
        '[--usermedia-lib PATH]');
    return 64;
  }

  final address = InternetAddress(opts['address']!);
  final port = int.parse(opts['port']!);
  final source = UserMediaH264Source(
    width: int.parse(opts['width']!),
    height: int.parse(opts['height']!),
    fps: int.parse(opts['fps']!),
    bitrate: int.parse(opts['bitrate']!),
    libraryPath: opts['usermedia-lib']!.isEmpty ? null : opts['usermedia-lib'],
  );
  final server = RtspServer(
    source: source,
    address: address,
    port: port,
    sessionName: 'webcam',
  );
  try {
    await server.start();
  } catch (e) {
    stderr.writeln('Failed to start: $e');
    return 1;
  }

  final host = address.address == '0.0.0.0' ? '127.0.0.1' : address.address;
  stdout.writeln('[webcam] ${source.deviceLabel} '
      '${source.encodedWidth}x${source.encodedHeight} H.264 Baseline');
  stdout.writeln('[webcam] rtsp://$host:$port/webcam');

  final done = Completer<void>();
  ProcessSignal.sigint.watch().listen((_) async {
    if (done.isCompleted) return;
    stdout.writeln('\nShutting down...');
    await server.stop();
    done.complete();
  });
  await done.future;
  return 0;
}

/// Minimal `--key value` parser; returns null on `-h/--help` or bad input.
Map<String, String>? _parse(List<String> args, Map<String, String> defaults) {
  final out = Map<String, String>.of(defaults);
  for (var i = 0; i < args.length; i++) {
    final a = args[i];
    if (a == '-h' || a == '--help') return null;
    final key = a.startsWith('--') ? a.substring(2) : null;
    if (key == null || !out.containsKey(key) || i + 1 >= args.length) {
      stderr.writeln('Unknown or incomplete option: $a');
      return null;
    }
    out[key] = args[++i];
  }
  return out;
}
