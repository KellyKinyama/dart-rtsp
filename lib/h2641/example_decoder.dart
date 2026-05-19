// example_decoder.dart

import 'dart:typed_data';
import 'dart:convert';

import 'h264_decoder.dart';

final Uint8List sampleH264 = Uint8List.fromList(
  base64Decode("AAAAAWdDMEKAQwEBAQA=AAAAAQpIMEKAQwECAQA=AAAAAQwQMEKAQwDgYwEA"),
);

void main() {
  print("=== Dart H.264 Decoder Example ===");

  final bytes = sampleH264;

  print("Loaded ${bytes.length} bytes (from embedded Base64 sample).");

  final decoder = H264Decoder();

  // Decode Annex-B H.264 stream
  Uint8List frame = decoder.decode(bytes);

  if (frame.isEmpty) {
    print("No decodable frame found.");
    return;
  }

  print("Decoded frame size: ${frame.length} Y bytes");

  final w = decoder.sps?.width ?? 0;
  final h = decoder.sps?.height ?? 0;

  print("Resolution: ${w}×${h}");

  print("First 16 Y samples: ${frame.take(16).toList()}");

  print("\n✅ Decoding completed.");
}
