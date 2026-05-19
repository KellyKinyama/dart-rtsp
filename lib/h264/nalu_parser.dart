// lib/h264/nalu_parser.dart
import 'dart:typed_data';

class AnnexBNaluParser {
  List<Uint8List> parse(Uint8List bytes) {
    final nalus = <Uint8List>[];
    int start = 0;

    for (int i = 0; i < bytes.length - 3; i++) {
      if (bytes[i] == 0x00 &&
          bytes[i + 1] == 0x00 &&
          bytes[i + 2] == 0x01) {
        if (i > start) {
          nalus.add(bytes.sublist(start, i));
        }
        start = i + 3;
      }
    }

    if (start < bytes.length) {
      nalus.add(bytes.sublist(start));
    }

    return nalus;
  }
}
