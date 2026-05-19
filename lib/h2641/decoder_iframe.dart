import 'dart:typed_data';

import 'bitstream.dart';
import 'cavlc.dart';
import 'idct.dart';
import 'intra_predict.dart';
import 'frame_buffer.dart';

class IFrameDecoder {
  final cavlc = Cavlc();
  final idct = H264Idct();
  final intra = IntraPredict();

  Uint8List decodeIFrame(int width, int height, List<List<int>> macroblocks) {
    final frame = Uint8List(width * height);

    int mbsWide = width ~/ 16;

    for (int mb = 0; mb < macroblocks.length; mb++) {
      final x = (mb % mbsWide) * 16;
      final y = (mb ~/ mbsWide) * 16;

      final coeff = macroblocks[mb];
      final out = List<int>.filled(16 * 16, 0);

      idct.inverse4x4(coeff, out);
      for (int j = 0; j < 16; j++) {
        for (int i = 0; i < 16; i++) {
          final px = x + i;
          final py = y + j;
          if (px < width && py < height) {
            frame[py * width + px] = out[j * 16 + i].clamp(0, 255);
          }
        }
      }
    }

    return frame;
  }
}