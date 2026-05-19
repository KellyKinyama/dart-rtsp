// lib/h264/decoder.dart
import 'dart:typed_data';

import 'nalu_parser.dart';
import 'sps_parser.dart';
import 'macroblock.dart';
import 'bitstream.dart';

class H264Decoder {
  final parser = AnnexBNaluParser();
  final spsParser = SpsParser();
  final iframe = IFrameDecoder();

  ParsedSps? activeSps;

  Uint8List decode(Uint8List annexB) {
    final nalus = parser.parse(annexB);

    for (var nalu in nalus) {
      final type = nalu[0] & 0x1F;

      if (type == 7) {
        activeSps = spsParser.parseSps(nalu);
        continue;
      }

      if (type == 5 || type == 1) {
        return decodeSlice(nalu);
      }
    }
    return Uint8List(0);
  }

  Uint8List decodeSlice(Uint8List slice) {
    final bs = BitStreamReader(slice);

    bs.readBits(8); // header

    // Frame construction simplified
    final width = activeSps?.width ?? 640;
    final height = activeSps?.height ?? 480;

    final frame = Uint8List(width * height);

    for (int mb = 0; mb < 10; mb++) {
      final mbData = iframe.decodeMacroblock(bs);
      // copy into frame (simplified)
    }

    return frame;
  }
}
