// lib/webrtc/webrtc_publisher.dart
import 'dart:typed_data';

/// Implement this with your custom WebRTC library.
abstract class IWebRtcPublisher {
  Future<void> init();
  Future<String> createOfferSdp();
  Future<void> setAnswerSdp(String sdp);

  /// MUST send H.264 frame to WebRTC pipeline (your library-specific).
  void sendH264Nalu(Uint8List nalu);
}

/// Example skeleton you will complete
class WebRtcPublisher implements IWebRtcPublisher {
  @override
  Future<void> init() async {
    // TODO: create RTCPeerConnection
    // TODO: add video track
    // TODO: configure codecs (H264)
  }

  @override
  Future<String> createOfferSdp() async {
    // TODO: generate SDP offer
    return "YOUR_OFFER_SDP";
  }

  @override
  Future<void> setAnswerSdp(String sdp) async {
    // TODO: apply remote answer
  }

  @override
  void sendH264Nalu(Uint8List nalu) {
    // TODO: push frame into WebRTC RtpSender
    // Example:
    // videoSender.sendH264Frame(nalu);
  }
}