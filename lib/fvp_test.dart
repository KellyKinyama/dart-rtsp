import 'dart:ffi';
import 'package:fvp/fvp.dart';
import 'package:fvp/mdk.dart'; // This provides the FFI bindings to MDK

void main() {
  // 1. Create the Player instance (Native MDK object)
  final player = Player();

  // 2. Configure RTSP specific options (Low Latency for Hikvision)
  // These are passed directly to the underlying FFmpeg/MDK engine
  player.setProperty("rtsp_transport", "tcp");
  player.setProperty("buffer-range", "0"); // Minimize buffering
  player.setDecoders(MediaType.video, ["Native", "FFmpeg"]);

  // 3. Set the media source
  final String rtspUrl =
      "rtsp://admin:password@192.168.1.100:554/Streaming/Channels/101";
  player.media = rtspUrl;

  // 4. Handle the state changes
  player.onStateChanged((oldState, newState) {
    print("State changed from $oldState to $newState");
  });

  // 5. Start the stream
  // player.state = PlayState.playing;

  // Keep the Dart process alive
  while (true) {
    // In a real CLI, you might process frames here via a callback
    // player.setVideoDecodedCallback((frame) => ...);
    Future.delayed(Duration(seconds: 1));
  }
}
