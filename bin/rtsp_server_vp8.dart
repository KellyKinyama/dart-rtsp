// dart_rtsp — VP8 RTSP server runner. Serves a VP8-in-IVF file on loop at
// rtsp://<bind>:<port>/live.sdp .
//
// Usage:
//   dart run bin/rtsp_server_vp8.dart                    # default IVF + bind
//   dart run bin/rtsp_server_vp8.dart C:\path\to\file.ivf
//   dart run bin/rtsp_server_vp8.dart --bind 0.0.0.0 --port 8554 file.ivf

import 'dart:async';
import 'dart:io';

import 'package:dart_rtsp/rtsp_server.dart';

const _candidateIvfPaths = <String>[
  r'C:\www\dart\dart-webrtc\example.ivf',
  r'C:\www\dart\dart-webrtc\output.ivf',
  r'C:\www\dart\dart-webrtc\output3.ivf',
];

Future<int> main(List<String> args) async {
  var bind = '127.0.0.1';
  var port = 8554;
  String? ivfPath;
  for (var i = 0; i < args.length; i++) {
    final a = args[i];
    switch (a) {
      case '--bind':
        bind = args[++i];
        break;
      case '--port':
        port = int.parse(args[++i]);
        break;
      case '-h':
      case '--help':
        stdout.writeln(
          'Usage: rtsp_server_vp8 [--bind ADDR] [--port N] [IVF_PATH]',
        );
        return 0;
      default:
        ivfPath = a;
    }
  }
  ivfPath ??= _candidateIvfPaths.cast<String?>().firstWhere(
    (p) => File(p!).existsSync(),
    orElse: () => null,
  );
  if (ivfPath == null) {
    stderr.writeln('No IVF file given and none of the defaults exist:');
    for (final p in _candidateIvfPaths) {
      stderr.writeln('  $p');
    }
    return 64;
  }
  final ivf = File(ivfPath);
  if (!ivf.existsSync()) {
    stderr.writeln('IVF not found: $ivfPath');
    return 66;
  }

  final server = RtspServer(
    frameSourceFactory: () => IvfFrameSource(ivf, loop: true),
  );
  await server.bind(InternetAddress(bind), port);
  stdout.writeln('[main] serving $ivfPath');
  stdout.writeln('[main] try: rtsp://$bind:$port/live.sdp');
  await Completer<Never>().future;
}
