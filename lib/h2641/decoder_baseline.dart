import 'dart:typed_data';

import 'motion_compensation.dart';
import 'frame_buffer.dart';
import 'decoder_iframe.dart';

class BaselineDecoder {
  final mc = MotionCompensation();
  final iframe = IFrameDecoder();
  final fb = FrameBuffer();

  Uint8List decodeFrame({
    required bool isIFrame,
    required int width,
    required int height,
    required List<List<int>> macroblocks,
    List<List<int>>? motionVectors,
  }) {
    if (isIFrame) {
      final frame = iframe.decodeIFrame(width, height, macroblocks);
      fb.saveAsReference(frame);
      return frame;
    }

    // P-FRAME
    if (fb.lastFrame == null) {
      throw Exception("No reference frame available for P-frame");
    }

    final frame = Uint8List(width * height);
    final ref = fb.lastFrame!;
    final mbsWide = width ~/ 16;

    for (int mb = 0; mb < macroblocks.length; mb++) {
      final x = (mb % mbsWide) * 16;
      final y = (mb ~/ mbsWide) * 16;

      // Motion vector
      final mv = motionVectors?[mb] ?? [0,0];
      final mvx = mv[0];
      final mvy = mv[1];

      // MC block
      final pred = mc.doMC(
        refFrame: ref,
        refWidth: width,
        refHeight: height,
        x: x,
        y: y,
        mvx: mvx,
        mvy: mvy,
      );

      // Residual
      final residual = macroblocks[mb];

      // Add prediction + residual
      for (int j = 0; j < 16; j++) {
        for (int i = 0; i < 16; i++) {
          final px = x + i;
          final py = y + j;

          if (px < width && py < height) {
            final idx = py * width + px;
            final v = pred[j * 16 + i] + residual[j * 16 + i];
            frame[idx] = v.clamp(0, 255);
          }
        }
      }
    }

    fb.saveAsReference(frame);
    return frame;
  }
}