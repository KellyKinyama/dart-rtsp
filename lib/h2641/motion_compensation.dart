import 'dart:typed_data';

class MotionCompensation {
  Uint8List doMC({
    required Uint8List refFrame,
    required int refWidth,
    required int refHeight,
    required int x,
    required int y,
    required int mvx,
    required int mvy,
  }) {
    final block = Uint8List(16 * 16);

    final srcX = x + (mvx >> 2);
    final srcY = y + (mvy >> 2);

    for (int j = 0; j < 16; j++) {
      for (int i = 0; i < 16; i++) {
        int px = srcX + i;
        int py = srcY + j;

        if (px < 0) px = 0;
        if (py < 0) py = 0;
        if (px >= refWidth) px = refWidth - 1;
        if (py >= refHeight) py = refHeight - 1;

        block[j * 16 + i] = refFrame[py * refWidth + px];
      }
    }

    return block;
  }
}