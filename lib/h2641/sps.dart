import 'dart:typed_data';
import 'bitstream.dart';

class SpsData {
  final int width;
  final int height;
  final int mbWidth;
  final int mbHeight;

  SpsData(this.width, this.height, this.mbWidth, this.mbHeight);
}

class SpsParser {
  SpsData parse(Uint8List rbsp) {
    final bs = BitStream(rbsp);

    bs.readBits(8); // NAL header

    final profile = bs.readBits(8);
    bs.readBits(8); // constraints
    final level = bs.readBits(8);

    int spsId = bs.readUE();

    int log2FrameNumMinus4 = bs.readUE();
    int picOrderCntType = bs.readUE();

    if (picOrderCntType == 0)
      bs.readUE();
    else if (picOrderCntType == 1) {
      bs.readBit();
      bs.readSE();
      bs.readSE();
      int cycles = bs.readUE();
      for (int i = 0; i < cycles; i++) {
        bs.readSE();
      }
    }

    int refFrames = bs.readUE();
    bs.readBit();

    int mbWidth = bs.readUE() + 1;
    int mbHeight = bs.readUE() + 1;
    int frameMbsOnly = bs.readBit();

    if (frameMbsOnly == 0) bs.readBit();
    int cropping = bs.readBit();

    int cropLeft = 0, cropRight = 0, cropTop = 0, cropBottom = 0;

    if (cropping == 1) {
      cropLeft = bs.readUE();
      cropRight = bs.readUE();
      cropTop = bs.readUE();
      cropBottom = bs.readUE();
    }

    int width = mbWidth * 16 - (cropLeft + cropRight) * 2;
    int height = mbHeight * 16 - (cropTop + cropBottom) * 2;

    return SpsData(width, height, mbWidth, mbHeight);
  }
}