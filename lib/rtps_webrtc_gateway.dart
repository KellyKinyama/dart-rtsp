import 'dart:typed_data';

import 'rtps_gateway_core.dart';
// import 'rtsp_to_h264.dart';
import 'package:your_webrtc/your_webrtc.dart';

class RtspWebRtcGateway {
  late RtspToH264 rtsp;
  late RTCPeerConnection pc;
  late RtpSender videoSender;

  Future<void> start(String rtspUrl) async {
    rtsp = RtspToH264();
    await rtsp.connect(rtspUrl);

    pc = await RTCPeerConnection.create();

    videoSender = await pc.addVideoTrack(codec: "H264");

    // Push H.264 NALUs into WebRTC
    rtsp.nalus.listen((Uint8List nalu) {
      videoSender.sendH264(nalu);  // your WebRTC library function
    });
  }
}