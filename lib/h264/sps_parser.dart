// lib/h264/sps_parser.dart
import 'dart:typed_data';
import 'bitstream.dart';

class ParsedSps {
  final int width;
  final int height;
  ParsedSps(this.width, this.height);
}

class SpsParser {
  ParsedSps parseSps(Uint8List sps) {
    final bs = BitStreamReader(sps);

    bs.readBits(8); // NAL header
    int profileIdc = bs.readBits(8);
    bs.readBits(8); // constraint
    int levelIdc = bs.readBits(8);
    bs.readUE(); // seq_parameter_set_id

    int log2MaxFrameNumMinus4 = bs.readUE();
    int picOrderCntType = bs.readUE();

    if (picOrderCntType == 0) {
      bs.readUE();
    }

    int numRefFrames = bs.readUE();
    bs.readBit(); // gaps_in_frame_num_value_allowed_flag

    int picWidthInMbs = bs.readUE() + 1;
    int picHeightInMapUnits = bs.readUE() + 1;

    int frameMbsOnlyFlag = bs.readBit();
    if (frameMbsOnlyFlag == 0) {
      bs.readBit(); 
    }

    int frameCroppingFlag = bs.readBit();
    int cropLeft = 0, cropRight = 0, cropTop = 0, cropBottom = 0;

    if (frameCroppingFlag == 1) {
      cropLeft = bs.readUE();
      cropRight = bs.readUE();
      cropTop = bs.readUE();
      cropBottom = bs.readUE();
    }

    int width = picWidthInMbs * 16 - (cropLeft + cropRight) * 2;
    int height = (picHeightInMapUnits * 16) - (cropTop + cropBottom) * 2;

    return ParsedSps(width, height);
  }
}