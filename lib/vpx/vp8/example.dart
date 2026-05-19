// example_vp8_decode.dart

import 'dart:io';
import 'vp8_iframe_decoder.dart';

void main() {
  print("=== VP8 I‑Frame‑Only Decoder Example ===");

  // Load VP8 keyframe (IVF or WebRTC keyframe payload)
  final file = File("keyframe.vp8");

  if (!file.existsSync()) {
    print("ERROR: keyframe.vp8 not found.");
    print("Provide a raw VP8 keyframe payload (not IVF header).");
    return;
  }

  final bytes = file.readAsBytesSync();

  final dec = VP8IDecoder();
  final frame = dec.decode(bytes);

  if (frame == null) {
    print("Decoding failed.");
    return;
  }

  print("Decoded VP8 I-frame");
  print("Resolution: ${frame.width} × ${frame.height}");
  print("Y-plane size: ${frame.y.length}");
  print("U-plane size: ${frame.u.length}");
  print("V-plane size: ${frame.v.length}");

  // Save Y plane for debugging
  File("yplane.y").writeAsBytesSync(frame.y);
  print("Saved Y-plane to yplane.y");
}