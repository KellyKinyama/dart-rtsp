// example_encoder_decoder.dart

import 'dart:typed_data';
import 'dart:convert';
import 'dart:io';

import 'h264_encoder.dart';
import 'h264_decoder.dart';

void main() {
  print("=== Dart H.264 Encoder + Decoder Example ===");

  //
  // 1. ENCODE A BLACK I-FRAME
  //

  final encoder = H264Encoder(16, 16); // small test frame
  final Uint8List encoded = encoder.encodeBlackFrame();

  print("Encoded H.264 size: ${encoded.length} bytes");

  // Save to disk (optional)
  File("encoded.h264").writeAsBytesSync(encoded);
  print("✅ Saved encoded.h264");


  //
  // 2. DECODE THE SAME FRAME
  //

  final decoder = H264Decoder();

  final Uint8List yPlane = decoder.decode(encoded);

  if (yPlane.isEmpty) {
    print("❌ Decoder returned empty frame!");
    return;
  }

  final width  = decoder.sps?.width ?? 0;
  final height = decoder.sps?.height ?? 0;

  print("Decoded Y-plane size: ${yPlane.length} bytes");
  print("Resolution: ${width}×${height}");

  // Print first pixel values
  print("First 16 Y values: ${yPlane.take(16).toList()}");

  //
  // 3. Save Y-plane (optional)
  //
  File("decoded.y").writeAsBytesSync(yPlane);
  print("✅ Saved decoded.y (Y-plane only)");

  print("\n✅ Encoder + Decoder test completed.");
}