import 'dart:typed_data';
import 'nalu.dart';

class NaluParser {
  List<Nalu> parse(Uint8List annexB) {
    final nalus = <Nalu>[];

    int start = 0;
    for (int i = 0; i < annexB.length - 3; i++) {
      if (annexB[i] == 0 && annexB[i + 1] == 0 && annexB[i + 2] == 1) {
        if (i > start) {
          final nal = _decodeNalu(annexB.sublist(start, i));
          if (nal != null) nalus.add(nal);
        }
        start = i + 3;
      }
    }

    if (start < annexB.length) {
      final nal = _decodeNalu(annexB.sublist(start));
      if (nal != null) nalus.add(nal);
    }

    return nalus;
  }

  Nalu? _decodeNalu(Uint8List data) {
    if (data.isEmpty) return null;

    final header = data[0];
    final type = header & 0x1F;

    // Remove emulation-prevention bytes (0x000003)
    final rbsp = <int>[];
    for (int i = 0; i < data.length; i++) {
      if (i + 2 < data.length &&
          data[i] == 0 && data[i + 1] == 0 && data[i + 2] == 3) {
        rbsp.add(0);
        rbsp.add(0);
        i += 2;
      } else {
        rbsp.add(data[i]);
      }
    }

    return Nalu(type, Uint8List.fromList(rbsp));
  }
}