// lib/h264/macroblock.dart
import 'dart:typed_data';
import 'bitstream.dart';
import 'cavlc.dart';

class IFrameDecoder {
  final cavlc = CavlcDecoder();

  Uint8List decodeMacroblock(BitStreamReader bs) {
    // very minimal example
    final luma = List<int>.filled(16 * 16, 0);

    for (int block = 0; block < 16; block++) {
      final coeffs = cavlc.decodeResidual(bs, 16);
      for (int i = 0; i < 16; i++) {
        luma[block * 16 + i] = coeffs[i];
      }
    }

    return Uint8List.fromList(luma);
  }
}