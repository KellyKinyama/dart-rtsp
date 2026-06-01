import 'dart:io';

import 'package:dart_rtsp/server/file_h264_source.dart';
import 'package:dart_rtsp/server/rtsp_server.dart';

/// Usage:
///   dart run bin/rtsp_server.dart [video.h264] [--port 8554] [--fps 25]
///
/// The video file must be raw H.264 in Annex-B format containing SPS/PPS.
/// Generate one with:
///   ffmpeg -f lavfi -i testsrc=size=640x480:rate=25 -t 10 \
///     -c:v libx264 -bsf:v h264_mp4toannexb -profile:v baseline \
///     -x264-params keyint=25:repeat-headers=1 -an sample.h264
Future<void> main(List<String> args) async {
  String videoPath = 'sample.h264';
  int port = 8554;
  int fps = 25;

  for (var i = 0; i < args.length; i++) {
    final a = args[i];
    if (a == '--port' && i + 1 < args.length) {
      port = int.parse(args[++i]);
    } else if (a == '--fps' && i + 1 < args.length) {
      fps = int.parse(args[++i]);
    } else if (!a.startsWith('--')) {
      videoPath = a;
    }
  }

  if (!File(videoPath).existsSync()) {
    stderr.writeln('Video file not found: $videoPath');
    stderr.writeln('Generate one with ffmpeg, e.g.:');
    stderr.writeln(
      '  ffmpeg -f lavfi -i testsrc=size=640x480:rate=25 -t 10 \\',
    );
    stderr.writeln(
      '    -c:v libx264 -profile:v baseline -bsf:v h264_mp4toannexb \\',
    );
    stderr.writeln(
      '    -x264-params keyint=25:repeat-headers=1 -an $videoPath',
    );
    exitCode = 2;
    return;
  }

  final source = FileH264Source(path: videoPath, frameRate: fps);
  final server = RtspServer(source: source, port: port);
  await server.start();

  ProcessSignal.sigint.watch().listen((_) async {
    stdout.writeln('\nShutting down...');
    await server.stop();
    exit(0);
  });
}
