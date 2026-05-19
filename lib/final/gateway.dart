// lib/gateway.dart
import 'rtsp_client.dart';
import 'webrtc_publisher.dart';

class RtspToWebRtcGateway {
  final RtspClient _rtsp = RtspClient();
  final IWebRtcPublisher _publisher;

  RtspToWebRtcGateway(this._publisher);

  Future<void> start(String rtspUrl) async {
    await _publisher.init();
    await _rtsp.connect(rtspUrl);

    // Stream H.264 → WebRTC track
    _rtsp.naluOut.stream.listen((nalu) {
      _publisher.sendH264Nalu(nalu);
    });
  }

  Future<String> createOffer() async {
    return _publisher.createOfferSdp();
  }

  Future<void> setAnswer(String sdp) async {
    return _publisher.setAnswerSdp(sdp);
  }
}
