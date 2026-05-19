import 'dart:convert';
import 'dart:typed_data';

/// Builds the SDP describing an H.264 RTP stream.
String buildH264Sdp({
  required String sessionName,
  required int payloadType,
  required int clockRate,
  required Uint8List sps,
  required Uint8List pps,
  String controlTrackId = 'trackID=0',
}) {
  final profileLevelId = sps.length >= 4
      ? sps.sublist(1, 4).map((b) => b.toRadixString(16).padLeft(2, '0')).join()
      : '42e01e';
  final spropParameterSets = '${base64.encode(sps)},${base64.encode(pps)}';

  final sdp = StringBuffer()
    ..writeln('v=0')
    ..writeln('o=- 0 0 IN IP4 127.0.0.1')
    ..writeln('s=$sessionName')
    ..writeln('c=IN IP4 0.0.0.0')
    ..writeln('t=0 0')
    ..writeln('a=tool:dart-rtsp')
    ..writeln('a=range:npt=0-')
    ..writeln('m=video 0 RTP/AVP $payloadType')
    ..writeln('a=rtpmap:$payloadType H264/$clockRate')
    ..writeln(
      'a=fmtp:$payloadType '
      'packetization-mode=1;'
      'profile-level-id=$profileLevelId;'
      'sprop-parameter-sets=$spropParameterSets',
    )
    ..writeln('a=control:$controlTrackId');

  // SDP requires CRLF line endings.
  return sdp.toString().replaceAll('\n', '\r\n');
}
